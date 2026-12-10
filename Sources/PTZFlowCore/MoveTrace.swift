import Foundation

/// A record of one move: what was planned, every speed command sent, and every position the camera reported.
///
/// This is how we can tell from the numbers, not from guessing at video, whether the camera followed the
/// plan smoothly. The app saves each trace as a CSV in ~/Library/Logs/PTZ Flow/Moves and shows a one-line
/// verdict for the last move.
public struct MoveTrace: Codable, Sendable {
    public struct Sample: Codable, Equatable, Sendable {
        /// Seconds since the move started (when the camera was at this position).
        public var t: Double
        public var pose: Pose
    }

    public struct Command: Codable, Equatable, Sendable {
        /// Seconds since the move started (when the command was sent).
        public var t: Double
        public var pan: Int
        public var tilt: Int
        public var zoom: Int
    }

    public var startedAt: Date
    public var from: Pose
    public var to: Pose
    public var duration: Double
    public var easing: Easing
    /// Motor lag used for the plan (seconds): a command sent at t shows up in the position at about t + lag.
    public var lag: Double
    /// How far ahead of the plan the commands were sent (seconds). The camera takes about this long to follow a
    /// command, so with a lead the camera's position at t matches the plan at t - lag + lead.
    public var lead: Double = 0
    public var samples: [Sample] = []
    public var commands: [Command] = []

    public init(startedAt: Date = Date(), from: Pose, to: Pose, duration: Double, easing: Easing, lag: Double) {
        self.startedAt = startedAt
        self.from = from
        self.to = to
        self.duration = duration
        self.easing = easing
        self.lag = lag
    }

    static func coord(_ p: Pose, _ a: SpeedMap.Axis) -> Double {
        switch a {
        case .pan: return Double(p.pan)
        case .tilt: return Double(p.tilt)
        case .zoom: return Double(p.zoom)
        }
    }

    static func step(_ c: Command, _ a: SpeedMap.Axis) -> Int {
        switch a {
        case .pan: return c.pan
        case .tilt: return c.tilt
        case .zoom: return c.zoom
        }
    }

    public func journey(_ a: SpeedMap.Axis) -> Double { Self.coord(to, a) - Self.coord(from, a) }

    /// The axis that moves the most (zoom counts an eighth, since its units are much finer).
    public var mainAxis: SpeedMap.Axis {
        SpeedMap.Axis.allCases.max { abs(journey($0)) / ($0 == .zoom ? 8 : 1) < abs(journey($1)) / ($1 == .zoom ? 8 : 1) } ?? .pan
    }

    /// One row per command or reading, ready for a spreadsheet.
    public var csv: String {
        var rows = ["time_s,kind,pan,tilt,zoom,planned_pan,planned_tilt,planned_zoom"]
        func planned(_ t: Double) -> Pose {
            from.interpolated(to: to, fraction: easing.value(duration > 0 ? (t - lag + lead) / duration : 1))
        }
        var events: [(Double, String)] = []
        for c in commands { events.append((c.t, String(format: "%.3f,cmd,%d,%d,%d,,,", c.t, c.pan, c.tilt, c.zoom))) }
        for s in samples {
            let p = planned(s.t)
            events.append((s.t, String(format: "%.3f,pos,%d,%d,%d,%d,%d,%d", s.t, s.pose.pan, s.pose.tilt, s.pose.zoom,
                                       p.pan, p.tilt, p.zoom)))
        }
        rows += events.sorted { $0.0 < $1.0 }.map(\.1)
        return rows.joined(separator: "\n") + "\n"
    }

    /// The speed the camera really moved at, measured between readings at least `window` seconds apart.
    /// Returns (mid-time, units per second) pairs.
    public func measuredSpeeds(_ a: SpeedMap.Axis, window: Double = 0.3) -> [(t: Double, speed: Double)] {
        var out: [(Double, Double)] = []
        var j = 0
        for i in samples.indices {
            while j < samples.count && samples[j].t - samples[i].t < window { j += 1 }
            guard j < samples.count else { break }
            let dt = samples[j].t - samples[i].t
            out.append(((samples[i].t + samples[j].t) / 2,
                        (Self.coord(samples[j].pose, a) - Self.coord(samples[i].pose, a)) / dt))
        }
        return out
    }

    /// How smoothly the move followed its plan.
    /// The axis the verdict is about: the bigger of pan and tilt, if either moves at all. Zoom runs at one
    /// steady step by design (it can't be eased), so measuring it against the easing curve would call every
    /// zoom "jerky"; it's judged only when nothing else moves.
    public var analysisAxis: SpeedMap.Axis {
        let p = abs(journey(.pan)), t = abs(journey(.tilt))
        if max(p, t) >= 24 { return p >= t ? .pan : .tilt }
        return .zoom
    }

    public func analysis() -> MoveAnalysis {
        let a = analysisAxis
        let j = journey(a)
        var result = MoveAnalysis(axis: a)
        if let last = samples.last {
            result.endMiss = max(abs(last.pose.pan - to.pan), abs(last.pose.tilt - to.tilt), abs(last.pose.zoom - to.zoom) / 8)
        }
        let span = (commands.last?.t ?? 0) - (commands.first?.t ?? 0)
        if span > 0 {
            var changes = 0
            for (x, y) in zip(commands, commands.dropFirst()) where x.pan != y.pan || x.tilt != y.tilt || x.zoom != y.zoom { changes += 1 }
            result.speedChangesPerSecond = Double(changes) / span
        }
        result.zoomOnly = a == .zoom
        guard a != .zoom, abs(j) >= 24, duration > 0 else { return result }
        // Lag: how far behind or ahead of the plan the camera was, as a share of the journey.
        for s in samples {
            let planned = easing.value((s.t - lag + lead) / duration)
            let actual = (Self.coord(s.pose, a) - Self.coord(from, a)) / j
            if planned > 0.05 && planned < 0.95 { result.worstLag = max(result.worstLag, abs(actual - planned) * 100) }
        }
        // Speed vs plan through the middle of the move, where the plan's speed is well above zero.
        var ratios: [Double] = []
        for m in measuredSpeeds(a) {
            let p = (m.t - lag + lead) / duration
            guard p > 0.15, p < 0.85 else { continue }
            let plannedSpeed = j * easing.slope(p) / duration
            guard abs(plannedSpeed) > 1e-6 else { continue }
            ratios.append(m.speed / plannedSpeed)
        }
        guard ratios.count >= 3 else { return result }
        let mean = ratios.reduce(0, +) / Double(ratios.count)
        let variance = ratios.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(ratios.count)
        result.wobble = variance.squareRoot() / max(abs(mean), 1e-6) * 100
        // A surge is the speed dropping well below the plan and coming back (a stall), or jumping well above it
        // and coming back (a lurch). Each one is what the eye sees as a jerk.
        var low = false, high = false
        for r in ratios {
            if !low && r < mean * 0.7 { low = true; result.surges += 1 } else if low && r > mean * 0.85 { low = false }
            if !high && r > mean * 1.3 { high = true; result.surges += 1 } else if high && r < mean * 1.15 { high = false }
        }
        return result
    }

    /// Teaches a SpeedMap what the camera really did in this move: wherever an axis was held near one step
    /// for a while, the distance it actually covered is compared with what the map predicted.
    public func learn(into map: inout SpeedMap, settle: Double = 0.15, weight: Double = 0.3) {
        guard samples.count >= 2, !commands.isEmpty else { return }
        // Zoom is left to the motion test (0.13.2): learning it from moves kept pulling the table up and down
        // (a long zoom spans very different speeds across the range), and on 12-09 it had drifted so far that
        // step 2 was taken for 1,700 units/s (really 700) and step 15 for half its real speed.
        for a in [SpeedMap.Axis.pan, .tilt] {
            var seen: [(step: Int, ratio: Double)] = []
            // Zoom near telephoto has a lower top speed than the table (which is measured mid-range): what's
            // seen there teaches that cap, not the table.
            var capSeen: [(zoom: Double, step: Int, speed: Double)] = []
            func isFalloff(_ z: Double) -> Bool { a == .zoom && z > 10240 }
            // Pairs of readings 0.4 s apart that start after the command in force has had time to take effect.
            var i = 0
            while i < samples.count {
                let s0 = samples[i]
                guard let k = samples.firstIndex(where: { $0.t >= s0.t + 0.4 }) else { break }
                let s1 = samples[k]
                defer { i = k }
                // Commands in force over [s0.t - lag, s1.t - lag].
                let t0 = s0.t - lag, t1 = s1.t - lag
                guard let before = commands.last(where: { $0.t <= t0 }) else { continue }
                // Skip windows right after a change: the camera is still getting to the new speed.
                let justChanged = commands.indices.contains { n in
                    n > 0 && commands[n].t > t0 - settle && commands[n].t <= t0 && Self.step(commands[n], a) != Self.step(commands[n - 1], a)
                }
                if justChanged { continue }
                var segments: [(t: Double, step: Int)] = [(t0, Self.step(before, a))]
                for c in commands where c.t > t0 && c.t <= t1 { segments.append((c.t, Self.step(c, a))) }
                let steps = segments.map(\.step)
                guard let lo = steps.min(), let hi = steps.max(), lo * hi > 0 else { continue }
                var weighted = 0.0, predicted = 0.0
                // Pan and tilt run slower zoomed in (the camera's speed by zoom); the map's table is zoomed out.
                let zoomMid = Double(s0.pose.zoom + s1.pose.zoom) / 2
                for (n, seg) in segments.enumerated() {
                    let end = n + 1 < segments.count ? segments[n + 1].t : t1
                    let d = end - seg.t
                    weighted += Double(seg.step) * d
                    predicted += map.speed(a, step: Double(seg.step), zoom: zoomMid) * d
                }
                let mean = weighted / (t1 - t0)
                guard abs(mean) >= 1, Double(hi - lo) <= max(2, 0.2 * abs(mean)), predicted != 0 else { continue }
                let moved = Self.coord(s1.pose, a) - Self.coord(s0.pose, a)
                guard abs(moved) >= (a == .zoom ? 40 : 6), (moved > 0) == (mean > 0) else { continue }
                if isFalloff(zoomMid) { capSeen.append((zoomMid, Int(mean.rounded()), moved / (s1.t - s0.t))) }
                else { seen.append((Int(abs(mean).rounded()), moved / predicted)) }
            }
            // A short steady run (a zoom now runs at one step for under a second) can fall across the fixed windows
            // above. Then measure each steady run as a whole.
            if seen.isEmpty && capSeen.isEmpty {
                var n = 0
                while n < commands.count {
                    let step = Self.step(commands[n], a)
                    var m = n + 1
                    while m < commands.count && Self.step(commands[m], a) == step { m += 1 }
                    defer { n = m }
                    guard step != 0, m < commands.count else { continue }
                    // Skip the camera's ramp (a zoom takes most of a second to reach speed): a run measured while
                    // it was still speeding up looks slow and would wrongly slow the whole table down.
                    let from = commands[n].t + lag + max(settle, 0.8), until = commands[m].t + lag
                    let inside = samples.filter { $0.t >= from && $0.t <= until }
                    guard let s0 = inside.first, let s1 = inside.last, s1.t - s0.t >= 0.25 else { continue }
                    let zoomMid = Double(s0.pose.zoom + s1.pose.zoom) / 2
                    let predicted = map.speed(a, step: Double(step), zoom: zoomMid) * (s1.t - s0.t)
                    let moved = Self.coord(s1.pose, a) - Self.coord(s0.pose, a)
                    guard predicted != 0, abs(moved) >= (a == .zoom ? 40 : 6), (moved > 0) == (step > 0) else { continue }
                    if isFalloff(zoomMid) { capSeen.append((zoomMid, step, moved / (s1.t - s0.t))) }
                    else { seen.append((abs(step), moved / predicted)) }
                }
            }
            for o in capSeen { map.learnZoomCap(at: o.zoom, step: o.step, measured: o.speed) }
            guard !seen.isEmpty else { continue }
            // Most of a wrong map is the whole scale being off (it was a guess), so first shift the whole axis
            // halfway toward the typical ratio, then refine the steps this move actually used.
            let ratios = seen.map(\.ratio).sorted()
            let typical = min(max(ratios[ratios.count / 2], 0.25), 4)
            if abs(typical - 1) > 0.05 { map.scale(a, by: 1 + 0.5 * (typical - 1)) }
            for o in seen {
                // The ratio was against the map before the shift; express it against the map as it is now.
                let before = 1 + (abs(typical - 1) > 0.05 ? 0.5 * (typical - 1) : 0)
                map.learn(a, step: o.step, measured: map.speed(a, step: Double(o.step)) * o.ratio / before, weight: weight)
            }
        }
        learnZoomCap(into: &map)
    }

    /// The zoom's lower top speed toward telephoto, from this move (0.14.2). Only the cap is taught, never the
    /// step table (that drifted when moves taught it). Uses the one steady zoom run, after its ramp and before
    /// its stop, in pairs of readings; only where the cap matters (past 8192, at fast steps).
    func learnZoomCap(into map: inout SpeedMap) {
        guard let first = commands.firstIndex(where: { $0.zoom != 0 }) else { return }
        let step = commands[first].zoom
        guard abs(step) >= 10 else { return }
        let stop = commands[(first + 1)...].first { $0.zoom != step }?.t ?? (commands.last?.t ?? 0)
        let from = commands[first].t + lag + 0.8, until = stop
        var run: [Sample] = []
        for s in samples where s.t >= from && s.t <= until {
            if let l = run.last, l.pose.zoom == s.pose.zoom { continue }
            run.append(s)
        }
        guard run.count >= 2 else { return }
        // Windows of at least 0.45 s (single 250 ms pairs jitter by ±30%), and only where this step's table
        // speed is at or above the cap, i.e. where the cap is what limits it. 0.15.1 also learned from slower
        // steps, whose noisy low readings could only pull the cap down: on 12-09 it fell from 0.62 to 0.53 at
        // zoom 10240 while step 15 really ran there at 0.85-0.95.
        var n = 0
        while n < run.count - 1 {
            let a = run[n]
            guard let k = run.indices.first(where: { $0 > n && run[$0].t - a.t >= 0.45 }) else { break }
            defer { n = k }
            let b = run[k]
            let dt = b.t - a.t
            guard dt <= 1.0 else { continue }
            let v = Double(b.pose.zoom - a.pose.zoom) / dt
            guard (v > 0) == (step > 0), abs(v) > 100 else { continue }
            let mid = Double(a.pose.zoom + b.pose.zoom) / 2
            guard mid > 8192, map.speed(.zoom, step: Double(abs(step))) >= map.zoomTopSpeed(atZoom: mid) * 0.95 else { continue }
            map.learnZoomCap(at: mid, step: abs(step), measured: abs(v), weight: 0.3)
        }
    }
}

/// The verdict on one move, in numbers.
public struct MoveAnalysis: Codable, Equatable, Sendable {
    public var axis: SpeedMap.Axis
    /// Stalls plus lurches in the middle of the move.
    public var surges = 0
    /// How much the speed wandered around the plan in the middle of the move (percent, 0 = perfectly even).
    public var wobble = 0.0
    /// Furthest the camera got from the planned curve (percent of the journey).
    public var worstLag = 0.0
    /// How far from the end point the last reading was (pan/tilt units, zoom counted an eighth).
    public var endMiss = 0
    /// How often the speed command changed.
    public var speedChangesPerSecond = 0.0

    public init(axis: SpeedMap.Axis) { self.axis = axis }

    /// Only the zoom moved (it runs at one steady speed, so there's no curve to compare it with).
    public var zoomOnly = false

    public var isSmooth: Bool { surges == 0 && wobble < 12 }

    public var summary: String {
        if zoomOnly { return String(format: "Zoom only (one steady speed): ended %d off", endMiss) }
        let verdict = isSmooth ? "Smooth" : (surges > 0 ? "\(surges) jerk\(surges == 1 ? "" : "s")" : "Uneven speed")
        return String(format: "%@: speed wobble %.0f%%, up to %.0f%% off the plan, ended %d off, %.0f speed changes/s",
                      verdict, wobble, worstLag, endMiss, speedChangesPerSecond)
    }
}

extension SpeedMap.Axis: Codable {}
