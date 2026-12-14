import AppKit
import CoreGraphics
import ImageIO
import IOKit.pwr_mgt
import ScreenCaptureKit
import Vision
import VideoToolbox


// Reel minigame, measured live: holding pushes the bar right at ~1.32 track-widths/s², releasing pulls it
// left at ~1.35, and input takes ~0.14 s (0.07-0.25 s) to act. Toggling fast with a held fraction averages
// out that uneven delay; the fraction rises with how far the fish leads and falls with the bar's speed.
// Rods differ (Artisan: ~+1.03 / -1.50), so `trim` (integral of the error) learns the hover level per reel.
// The error and speed fed in are *predicted* for when this input lands (see predictReel), so the gains can be
// stiff. Tuned in a simulator replaying recorded fish paths: on a bar of +-60 px the fish stays inside 82% of
// the time vs 73% with plain look-ahead (+-103 px: 96% vs 94%).
let tuneKP = Double(ProcessInfo.processInfo.environment["FISCH_KP"] ?? "") ?? 16
let tuneKD = Double(ProcessInfo.processInfo.environment["FISCH_KD"] ?? "") ?? 4
let tuneLead = Double(ProcessInfo.processInfo.environment["FISCH_LEAD"] ?? "") ?? 0
let tuneBias = Double(ProcessInfo.processInfo.environment["FISCH_BIAS"] ?? "") ?? 0
let tuneChase = Double(ProcessInfo.processInfo.environment["FISCH_CHASE"] ?? "") ?? 0.45
func reelDuty(error: Double, barSpeed: Double, trim: Double, barWidth: Double = 0.2, hover: Double = 0.505, fishSpeed: Double = 0) -> Double {
    // A narrow bar needs tighter centering and more braking to avoid oscillating across the fish.
    let gain = min(1.6, max(1, 0.2 / max(barWidth, 0.01)))
    // Follow a fish moving away. Keep full braking when it stops or turns toward the bar.
    let chaseSpeed = error * fishSpeed > 0 ? min(tuneChase, max(-tuneChase, fishSpeed)) : 0
    let relativeSpeed = barSpeed - chaseSpeed
    // Tried and rejected in the simulator (36 recorded reels): a dead zone for wide bars, and other gains than 16/4 (see HANDOFF-OVERNIGHT.md).
    return min(1, max(0, hover + gain * (tuneKP * error - tuneKD * sqrt(gain) * relativeSpeed) + trim))
}

// Where bar and fish will be when an input sent now reaches the game (~0.14 s), in track widths.
// Fits position and speed over the last readings, then plays forward the inputs already sent but not landed,
// using average rod physics (hold +1.18, release -1.42 track-widths/s^2; rods differ, `trim` absorbs the rest).
// The bar bounces off the track's walls (about 0.6 of its speed comes back, measured on 28 recorded hits); the controller's model used to stop it dead.
let modelRestitution = Double(ProcessInfo.processInfo.environment["FISCH_E"] ?? "") ?? 0
let truthRestitution = Double(ProcessInfo.processInfo.environment["FISCH_TRUE_E"] ?? "") ?? 0 // simulator truth only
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
            speed = -speed * modelRestitution
        }
        t += dt
    }
}

// Tuned in the simulator on 67 recorded reels with bouncing walls (tools/fishpaths-all.json): earlier, firmer braking before a wall cut exits by ~30%.
let wallBrakeDecel = Double(ProcessInfo.processInfo.environment["FISCH_WB_DECEL"] ?? "") ?? 0.6
let wallBrakeMargin = Double(ProcessInfo.processInfo.environment["FISCH_WB_MARGIN"] ?? "") ?? 0.03
func wallBrake(bar: Double, speed: Double, width: Double, physics: BarPhysics) -> Double? {
    let edge = width / 2
    let clearance = speed > 0 ? 1 - edge - bar : bar - edge
    let deceleration = speed > 0 ? physics.pull : physics.push
    guard abs(speed) > 0.08, clearance <= speed * speed / (2 * max(0.25, deceleration * wallBrakeDecel)) + wallBrakeMargin else { return nil }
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
    let target = min(1 - edge, max(edge, fish + fishSpeed * (lag + tuneLead) + tuneBias * (0.5 - fish)))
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
