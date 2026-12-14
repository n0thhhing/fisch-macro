// Menu-bar companion for the Fisch macro: live status, catch streak, perfect rate, start / stop, recording switch.
// Read-only on the macro: it parses logs/fisch-YYYYMMDD.log and signals the process; it never touches the game.
import SwiftUI
import AppKit

let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FISCH_DIR"] ?? "/Users/levi.napz/Projects/fisch-macro")

enum Outcome { case perfect, good, lost
    var color: Color { switch self { case .perfect: return .mint; case .good: return .yellow; case .lost: return .red } }
}

@MainActor final class Model: ObservableObject {
    @Published var pid: Int32?
    @Published var perfect = 0
    @Published var good = 0
    @Published var lost = 0
    @Published var streak = 0
    @Published var recent: [Outcome] = []
    @Published var stage = ""
    @Published var lastEvent = ""
    @Published var uptime = ""
    @Published var level = ""   // logs/level.txt, written by whoever last read it off the screen (the HUD is hidden while fishing)
    @Published var best = 0
    @Published var perHour = 0
    private var catchTimes: [Double] = []
    @Published var recording = !FileManager.default.fileExists(atPath: root.appendingPathComponent("logs/norecord").path)
    private var path = "", offset: UInt64 = 0
    private var timer: Timer?

    var running: Bool { pid != nil }
    var reels: Int { perfect + good + lost }
    var perfectRate: Double { reels == 0 ? 0 : Double(perfect) / Double(reels) }
    var stageText: String {
        guard running else { return "Stopped" }
        switch stage { case "reel": return "Reeling"; case "casting", "cast": return "Casting"; case "bite": return "Waiting for a bite"
                       case "settle": return "Settling"; default: return "Fishing" }
    }

    init() { refresh(); timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in Task { @MainActor in self?.refresh() } } }

    func refresh() {
        pid = Self.pgrep()
        recording = !FileManager.default.fileExists(atPath: root.appendingPathComponent("logs/norecord").path)
        level = (try? String(contentsOf: root.appendingPathComponent("logs/level.txt"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? level
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd"
        let p = root.appendingPathComponent("logs/fisch-\(f.string(from: Date())).log").path
        if p != path { path = p; offset = 0; perfect = 0; good = 0; lost = 0; streak = 0; best = 0; perHour = 0; recent = []; catchTimes = [] }
        guard let h = FileHandle(forReadingAtPath: path) else { return }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        if size < offset { offset = 0 }
        try? h.seek(toOffset: offset)
        guard let data = try? h.readToEnd(), !data.isEmpty else { return }
        offset += UInt64(data.count)
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") { parse(String(line)) }
    }

    private func parse(_ l: String) {
        if l.contains("evt catch result:") {
            let o: Outcome
            if l.contains("LOST") { o = .lost; lost += 1; streak = 0 }
            else if l.contains(": PERFECT") { o = .perfect; perfect += 1; streak += 1 }
            else { o = .good; good += 1; streak += 1 }
            recent.append(o); if recent.count > 64 { recent.removeFirst() }
            best = max(best, streak)
            if let t = Self.seconds(l) { catchTimes.append(t); catchTimes.removeAll { t - $0 > 600 }; perHour = catchTimes.count * 6 }
        } else if let r = l.range(of: "stage ") , l.contains(" -> ") {
            stage = l[r.upperBound...].components(separatedBy: " -> ").last?.trimmingCharacters(in: .whitespaces) ?? stage
        } else if l.hasPrefix("Status: up ") {
            uptime = l.dropFirst(11).components(separatedBy: ",").first ?? ""
        }
        if l.contains("] evt ") { lastEvent = l.components(separatedBy: "] evt ").last?.components(separatedBy: "  [").first ?? lastEvent }
    }

    static func seconds(_ l: String) -> Double? { // "[v 22:33:06] ..." -> seconds of day
        guard l.hasPrefix("[v "), l.count > 11 else { return nil }
        let p = l.dropFirst(3).prefix(8).split(separator: ":").compactMap { Double($0) }
        return p.count == 3 ? p[0] * 3600 + p[1] * 60 + p[2] : nil
    }

    static func pgrep() -> Int32? {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep"); p.arguments = ["-x", "Fisch"]
        let out = Pipe(); p.standardOutput = out
        try? p.run(); p.waitUntilExit()
        return Int32(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").first ?? "")
    }

    func stopAfterReel() { if let pid { kill(pid, SIGTERM) } }
    func startOrRestart() { // the macro needs the screen-recording permission of a terminal app, so it is started through Terminal
        let cmd = "cd '\(root.path)' && ./restart-macro.sh"
        let s = NSAppleScript(source: "tell application \"Terminal\" to do script \"\(cmd)\"")
        var err: NSDictionary?; s?.executeAndReturnError(&err)
    }
    func setRecording(_ on: Bool) {
        let flag = root.appendingPathComponent("logs/norecord")
        if on { try? FileManager.default.removeItem(at: flag) } else { FileManager.default.createFile(atPath: flag.path, contents: nil) }
        recording = on
    }
}

func fmt(_ n: Int) -> String { let f = NumberFormatter(); f.numberStyle = .decimal; return f.string(from: NSNumber(value: n)) ?? "\(n)" }

// Plain system look: SF Pro, semantic colours, native glass controls, an inset-grouped list like System Settings.
extension View {
    // An inset group that stays visible on glass: a clearer fill plus a hairline edge, so its inset reads as padding inside a box, not as misalignment.
    func insetBox() -> some View {
        background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.primary.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
    }
}

struct Group: View {
    let rows: [(String, String, Color)]
    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                HStack {
                    Text(r.0).font(.system(size: 13))
                    Spacer()
                    Text(r.1).font(.system(size: 13)).monospacedDigit().foregroundStyle(r.2)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                if i < rows.count - 1 { Divider().opacity(0.6).padding(.leading, 14) }
            }
        }
        .insetBox()
    }
}

struct ContentView: View {
    @ObservedObject var m: Model
    var collapse: (() -> Void)? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Circle().fill(m.running ? Color.green : Color.secondary).frame(width: 7, height: 7)
                Text(m.running ? m.stageText : "Stopped").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
                if let collapse {
                    Button(action: collapse) { Image(systemName: "chevron.up").font(.system(size: 11, weight: .semibold)).frame(width: 22, height: 22) }
                        .buttonStyle(.glass).buttonBorderShape(.circle).help("Collapse")
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Catch streak").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                Text(fmt(m.streak)).font(.system(size: 64, weight: .semibold)).tracking(-1.5).monospacedDigit().contentTransition(.numericText())
                    .minimumScaleFactor(0.5).lineLimit(1)
                Text("Best today \(fmt(m.best))").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            HStack(spacing: 0) {   // spread edge to edge so the strip lines up with the list below
                let dots = Array(m.recent.suffix(26).enumerated())
                ForEach(dots, id: \.offset) { i, o in
                    Circle().fill(o == .perfect ? Color.primary : o == .good ? Color.primary.opacity(0.4) : Color.red).frame(width: 6, height: 6)
                        .transition(.scale.combined(with: .opacity))
                    if i < dots.count - 1 { Spacer(minLength: 0) }
                }
                if m.recent.isEmpty { Circle().fill(.primary.opacity(0.2)).frame(width: 6, height: 6); Spacer() }
            }
            .animation(.snappy, value: m.recent.count)
            Group(rows: [("Level", m.level.isEmpty ? "–" : m.level, .primary),
                         ("Perfect", m.reels == 0 ? "–" : String(format: "%.1f%%", m.perfectRate * 100), .secondary),
                         ("Reels today", fmt(m.reels), .secondary),
                         ("Per hour", m.perHour == 0 ? "–" : "\(m.perHour)", .secondary),
                         ("Lost", "\(m.lost)", m.streak < 25 && m.lost > 0 ? .red : .secondary)])
            HStack {
                Text("Record clips").font(.system(size: 13))
                Spacer()
                Toggle("", isOn: Binding(get: { m.recording }, set: { m.setRecording($0) })).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .insetBox()
            HStack(spacing: 8) {
                Button { m.startOrRestart() } label: { Text(m.running ? "Restart" : "Start").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent)
                Button { m.stopAfterReel() } label: { Text("Stop after reel").frame(maxWidth: .infinity) }
                    .buttonStyle(.glass).disabled(!m.running)
            }.controlSize(.large)
        }
        .padding(18).frame(width: 300)
        .contextMenu {
            Button("Open logs") { NSWorkspace.shared.open(root.appendingPathComponent("logs")) }
            Divider()
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
    }
}

struct HudView: View {
    @ObservedObject var m: Model
    @ObservedObject var hud: Hud
    @Namespace private var ns
    var body: some View {
        GlassEffectContainer(spacing: 24) {
            ZStack(alignment: .topTrailing) {
                if hud.shown {
                    ContentView(m: m, collapse: { hud.request?(false) })
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 36, style: .continuous))
                        .glassEffectID("hud", in: ns)
                } else {
                    HStack(spacing: 8) {
                        Circle().fill(m.running ? Color.green : Color.secondary).frame(width: 7, height: 7)
                        Text(fmt(m.streak)).font(.system(size: 16, weight: .semibold)).monospacedDigit().contentTransition(.numericText())
                    }
                    .frame(width: 104, height: 36)
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .glassEffectID("hud", in: ns)
                    .contentShape(Capsule())
                    .onTapGesture { hud.request?(true) }
                    .contextMenu {
                        Button("Open logs") { NSWorkspace.shared.open(root.appendingPathComponent("logs")) }
                        Divider()
                        Button("Quit") { NSApplication.shared.terminate(nil) }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
        .animation(.snappy, value: m.streak)
        .animation(.snappy, value: m.running)
        .padding(2)
        .environment(\.controlActiveState, .key)   // the panel is never key; without this the glass buttons and switch draw as inactive
    }
}

@MainActor final class Hud: ObservableObject {
    @Published var shown = false          // what the view shows; flipped inside withAnimation so the glass morphs
    var request: ((Bool) -> Void)?        // the window is grown BEFORE expanding and shrunk AFTER collapsing, so it never resizes mid-animation (that crashed AppKit)
}

// Never becomes key or active, so clicking it leaves Roblox in front and the macro's focus guard stays quiet.
final class HudPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var panel: HudPanel!, host: NSHostingView<HudView>!
    var model: Model!, hud: Hud!
    let pill = CGSize(width: 108, height: 40)
    var card = CGSize(width: 304, height: 480)
    @MainActor func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
        model = Model(); hud = Hud()
        card = NSHostingView(rootView: ContentView(m: model).padding(2)).fittingSize   // measured once; the window is then sized by hand
        host = NSHostingView(rootView: HudView(m: model, hud: hud))
        host.sizingOptions = []
        panel = HudPanel(contentRect: NSRect(origin: .zero, size: pill), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true; panel.level = .floating; panel.hidesOnDeactivate = false
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false; panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = host
        let vf = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrame(NSRect(x: vf.maxX - 16 - pill.width, y: vf.maxY - 12 - pill.height, width: pill.width, height: pill.height), display: true)
        panel.orderFrontRegardless()
        hud.request = { [weak self] open in self?.toggle(open) }
        if ProcessInfo.processInfo.environment["FISCH_HUD_DEBUG"] != nil { print(panel.windowNumber, panel.frame.minX, panel.frame.minY, panel.frame.width, panel.frame.height, NSScreen.main?.frame.height ?? 0, card.width, card.height); fflush(stdout) }
    }
    @MainActor func setSize(_ s: CGSize) { // top-right corner stays put
        let f = panel.frame
        panel.setFrame(NSRect(x: f.maxX - s.width, y: f.maxY - s.height, width: s.width, height: s.height), display: true)
    }
    @MainActor func toggle(_ open: Bool) {
        if open {
            setSize(card)
            DispatchQueue.main.async { withAnimation(.smooth(duration: 0.5)) { self.hud.shown = true } }
        } else {
            withAnimation(.smooth(duration: 0.45)) { hud.shown = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, !self.hud.shown else { return }
                self.setSize(self.pill)
            }
        }
    }
}

@main struct FischMenuApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    init() {
        let a = CommandLine.arguments
        if a.count > 2, a[1] == "--do" { // `--do stop|start`: runs the same action as the buttons, for testing without clicking
            MainActor.assumeIsolated { let m = Model(); if a[2] == "stop" { m.stopAfterReel() } else { m.startOrRestart() } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
        }
    }
    var body: some Scene { Settings { EmptyView() } }
}
