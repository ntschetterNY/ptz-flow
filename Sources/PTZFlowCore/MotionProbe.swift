import Foundation

/// One measured speed step.
public struct ProbeLevel: Codable, Equatable, Sendable {
    public var axis: SpeedMap.Axis
    public var step: Int
    /// Steady speed at this step (position units per second), or 0 if it didn't move.
    public var speed: Double
    /// Time from sending the command until the camera reached 90% of that speed (includes network lag).
    public var rampTime: Double
    /// How much the speed wandered while the command stayed the same (percent). This is the camera itself.
    public var wobble: Double
    /// How far the camera kept going after the stop command (units).
    public var coast: Double
}

/// Everything the motion test found.
public struct MotionProbeReport: Codable, Sendable {
    public var date = Date()
    public var host = ""
    /// Average time between position readings (seconds).
    public var readInterval = 0.0
    /// Round trip for a position inquiry (seconds).
    public var roundTrip = 0.0
    /// How much the readings jump around while the camera is still (units, largest change seen).
    public var stillNoise = 0
    public var levels: [ProbeLevel] = []
    /// Pan speed at the same step, zoomed in, as a share of the speed zoomed out (1 = no "speed by zoom").
    public var panSpeedZoomedIn: Double?
    /// Zoom positions of the two "speed by zoom" measurements.
    public var zoomedOutAt: Int?
    public var zoomedInAt: Int?

    public init() {}

    public func levels(_ a: SpeedMap.Axis) -> [ProbeLevel] { levels.filter { $0.axis == a }.sorted { $0.step < $1.step } }

    /// Writes the measured speeds into a SpeedMap (anchors in between are interpolated).
    public func apply(to map: inout SpeedMap) {
        for a in SpeedMap.Axis.allCases {
            let measured = levels(a).filter { $0.speed > 0 }
            guard measured.count >= 3 else { continue }
            var ys = map.values(a)
            for (i, anchor) in SpeedMap.anchors(a).enumerated() {
                ys[i] = Self.interpolate(measured, at: Double(anchor))
            }
            for i in 1..<ys.count where ys[i] < ys[i - 1] * 1.01 { ys[i] = ys[i - 1] * 1.01 }
            map.setValues(a, ys)
            map.samples[a.rawValue] = max(map.samples[a.rawValue], measured.count)
        }
        if let f = panSpeedZoomedIn, f > 0 {
            map.zoomSlowdown = SpeedMap.ZoomSlowdown(zoomedOut: zoomedOutAt ?? 1500, zoomedIn: zoomedInAt ?? 11000,
                                                      factor: abs(f - 1) > 0.1 ? f : 1)
        }
    }

    /// Reads the "speed by zoom" result back out of a report's text (reports before 0.11.3 were saved as text only),
    /// so a speed map can allow for it without running the test again.
    public static func zoomSlowdown(fromText text: String) -> SpeedMap.ZoomSlowdown? {
        guard let r = text.range(of: #"Pan moves [0-9]+% (slower|faster) when zoomed in"#, options: .regularExpression) else { return nil }
        let words = text[r].split(separator: " ")
        guard words.count >= 4, let pct = Double(words[2].dropLast()) else { return nil }
        let f = words[3] == "slower" ? 1 - pct / 100 : 1 + pct / 100
        guard f > 0.05 else { return nil }
        return SpeedMap.ZoomSlowdown(zoomedOut: 1500, zoomedIn: 11000, factor: f)
    }

    static func interpolate(_ ls: [ProbeLevel], at s: Double) -> Double {
        guard let first = ls.first, let last = ls.last else { return 0 }
        if s <= Double(first.step) { return first.speed * s / Double(first.step) }
        // Above the fastest step tried, assume speed keeps growing with the step (a PTZ head's steps are close
        // to linear at the top). Holding it flat would make the map ask for the top step for any faster speed.
        if s >= Double(last.step) { return last.speed * s / Double(last.step) }
        for (x, y) in zip(ls, ls.dropFirst()) where Double(x.step) <= s && s <= Double(y.step) {
            let f = (s - Double(x.step)) / Double(y.step - x.step)
            return x.speed + f * (y.speed - x.speed)
        }
        return last.speed
    }

    /// Plain-language findings, most important first.
    public var findings: [String] {
        var out: [String] = []
        let names: [SpeedMap.Axis: String] = [.pan: "Pan", .tilt: "Tilt", .zoom: "Zoom"]
        for a in SpeedMap.Axis.allCases {
            let ls = levels(a).filter { $0.speed > 0 }
            guard ls.count >= 2, let name = names[a] else { continue }
            // Steps that do the same thing: the camera rounds our fine steps to fewer real speeds.
            var groups: [[ProbeLevel]] = [[ls[0]]]
            for l in ls.dropFirst() {
                if let g = groups.last?.first, abs(l.speed - g.speed) <= max(g.speed * 0.05, 1) { groups[groups.count - 1].append(l) }
                else { groups.append([l]) }
            }
            let flat = groups.filter { $0.count > 1 }
            if !flat.isEmpty {
                let text = flat.prefix(4).map { "\($0.first!.step)–\($0.last!.step)" }.joined(separator: ", ")
                out.append("\(name): steps \(text) all move at the same speed, so the camera has fewer real speeds than the steps we send (\(groups.count) different speeds out of \(ls.count) steps tried).")
            }
            // How much ONE step changes the speed. A speed curve that bends upward is fine as long as each single
            // step is a small change; what shows on camera is a big change from one step to the next.
            // (Pan/tilt below step 8 are left out: there every step is naturally a big share of a tiny speed.)
            var worst: (Int, Int, Double)?
            for (x, y) in zip(ls, ls.dropFirst()) where x.step >= (a == .zoom ? 1 : 8) && y.step > x.step {
                let perStep = pow(y.speed / max(x.speed, 1e-6), 1 / Double(y.step - x.step)) - 1
                if worst == nil || perStep > worst!.2 { worst = (x.step, y.step, perStep) }
            }
            if let w = worst, w.2 > 0.15 {
                let rangeText = w.1 - w.0 == 1 ? "from step \(w.0) to \(w.1)" : "between steps \(w.0) and \(w.1)"
                if a == .zoom {
                    out.append(String(format: "Zoom: one step changes the zoom speed by up to %.0f%% (%@). That's too coarse to ease through without a visible surge, so PTZ Flow runs each zoom at one steady step and lets the camera's own ramp soften the start and stop.", w.2 * 100, rangeText))
                } else {
                    out.append(String(format: "%@: one step changes the speed by up to %.0f%% (%@). Moves that change step there may show a small surge.", name, w.2 * 100, rangeText))
                }
            }
            let wobbly = ls.filter { $0.wobble > 10 }
            if !wobbly.isEmpty {
                out.append("\(name): even at a fixed step the camera's own speed wanders by more than 10% at steps \(wobbly.prefix(6).map { String($0.step) }.joined(separator: ", ")). No software can make those steps smooth.")
            }
            let ramps = ls.map(\.rampTime).sorted()
            let median = ramps[ramps.count / 2]
            out.append(String(format: "%@: the camera takes about %.2f s to reach a new speed (including the network).", name, median))
        }
        if let r = panSpeedZoomedIn, abs(r - 1) > 0.1 {
            out.append(String(format: "Pan moves %.0f%% %@ when zoomed in than zoomed out at the same step. That's the camera's \"speed by zoom\" setting: it changes pan speed as the zoom changes, which fights a move that pans and zooms together. PTZ Flow now allows for it, but turning it off in the BirdDog web page (PTZ settings) is still better.", abs(r - 1) * 100, r < 1 ? "slower" : "faster"))
        }
        if readInterval > 0.1 {
            out.append(String(format: "Position readings are slow (one every %.0f ms). That usually means a VPN or a busy network. The speeds above are still right, but run the test again on the church network for the best numbers.", readInterval * 1000))
        }
        out.append(String(format: "Position readings arrive every %.0f ms (round trip %.0f ms). Still-camera reading noise: %d unit%@.",
                          readInterval * 1000, roundTrip * 1000, stillNoise, stillNoise == 1 ? "" : "s"))
        return out
    }

    /// The whole report as text, for the file and the app.
    public var text: String {
        var lines = ["PTZ Flow motion test, \(ISO8601DateFormatter().string(from: date))", "Camera: \(host)", "", "Findings:"]
        lines += findings.map { "• " + $0 }
        lines += ["", "Measured steps (speed in position units per second):", "axis  step   speed   ramp_s  wobble_%  coast"]
        for l in levels.sorted(by: { ($0.axis.rawValue, $0.step) < ($1.axis.rawValue, $1.step) }) {
            let name = "\(l.axis)".padding(toLength: 5, withPad: " ", startingAt: 0)
            lines.append(name + String(format: " %4d %8.1f %8.2f %9.1f %6.0f", l.step, l.speed, l.rampTime, l.wobble, l.coast))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Measures how this camera really moves: every speed step's real speed, how long it takes to change speed,
/// whether it holds a steady speed, how far it coasts after stopping, and whether zoom changes pan speed.
/// Takes about a minute and a half; the camera moves around its current position and comes back.
public final class MotionProbe: @unchecked Sendable {
    public let camera: PTZCamera
    /// Steps to try. Pan includes every SpeedMap anchor so the result can replace the learned map.
    public var panSteps = [1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20, 24, 28, 32, 40, 48, 64, 80, 96, 128, 160, 192, 255]
    public var tiltSteps = [1, 2, 3, 4, 6, 8, 12, 16, 24, 32, 48, 64, 96, 128, 192, 255]
    public var zoomSteps = Array(1...15)
    /// Longest a single step is held (seconds). Shortened in tests.
    public var maxHold = 3.0
    public var minHold = 1.0
    /// Zoom positions used for the "speed by zoom" check and the zoom sweep.
    public var wideZoom = 1500
    public var teleZoom = 11000

    private let samples = Locked<[(t: Date, pose: Pose)]>([])
    /// Time between readings, measured at the start of the test.
    private var readInterval = 0.05
    private let rtts = Locked<[Double]>([])

    public init(camera: PTZCamera) { self.camera = camera }

    public func run(host: String = "", progress: @escaping @Sendable (Double, String) -> Void = { _, _ in }) async -> MotionProbeReport? {
        guard let start = await camera.readPose() else { return nil }
        var report = MotionProbeReport()
        report.host = host
        let reader = Task { [camera, samples, rtts] in
            while !Task.isCancelled {
                let asked = Date()
                if let p = await camera.readPose() {
                    let rtt = Date().timeIntervalSince(asked)
                    samples.value.append((asked.addingTimeInterval(rtt / 2), p))
                    rtts.value.append(rtt)
                }
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
        }
        defer { reader.cancel() }

        let total = Double(panSteps.count + tiltSteps.count + zoomSteps.count + 4)
        var done = 0.0
        func tick(_ what: String) { done += 1; progress(min(done / total, 0.99), what) }

        // Still: how noisy are the readings, how often do they come?
        progress(0, "Measuring position readings")
        await camera.rush(to: Pose(pan: start.pan, tilt: start.tilt, zoom: wideZoom))
        try? await Task.sleep(nanoseconds: 300_000_000)
        let quietFrom = Date()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let quiet = samples.value.filter { $0.t >= quietFrom }
        if quiet.count >= 2 {
            report.readInterval = (quiet.last!.t.timeIntervalSince(quiet.first!.t)) / Double(quiet.count - 1)
            func spread(_ f: (Pose) -> Int) -> Int { (quiet.map { f($0.pose) }.max() ?? 0) - (quiet.map { f($0.pose) }.min() ?? 0) }
            report.stillNoise = max(spread { $0.pan }, spread { $0.tilt })
        }
        readInterval = report.readInterval > 0 ? report.readInterval : 0.05
        let r = rtts.value
        report.roundTrip = r.isEmpty ? 0 : r.reduce(0, +) / Double(r.count)
        tick("Readings measured")
        if Task.isCancelled { camera.stopAll(); return nil }

        var dir = 1
        for s in panSteps {
            guard !Task.isCancelled else { break }
            if let l = await measure(.pan, step: s * dir, minDistance: 60, maxDistance: 2500) { report.levels.append(l) }
            dir = -dir
            tick("Pan step \(s)")
        }
        for s in tiltSteps {
            guard !Task.isCancelled else { break }
            if let l = await measure(.tilt, step: s * dir, minDistance: 40, maxDistance: 900) { report.levels.append(l) }
            dir = -dir
            tick("Tilt step \(s)")
        }
        // Does zooming in change pan speed? Same step, zoomed out then in.
        if !Task.isCancelled {
            let reference = report.levels(.pan).first { $0.step == 32 }?.speed
            await camera.rush(to: Pose(pan: start.pan, tilt: start.tilt, zoom: teleZoom))
            tick("Zooming in")
            if let tele = await measure(.pan, step: 32, minDistance: 60, maxDistance: 800), let reference, reference > 0 {
                report.panSpeedZoomedIn = tele.speed / reference
                report.zoomedOutAt = wideZoom
                report.zoomedInAt = teleZoom
            }
            tick("Pan zoomed in")
        }
        // Zoom: start from the middle so neither end stop is reached.
        if !Task.isCancelled {
            await camera.rush(to: Pose(pan: start.pan, tilt: start.tilt, zoom: (wideZoom + teleZoom) / 2))
            dir = 1
            for s in zoomSteps {
                guard !Task.isCancelled else { break }
                if let l = await measure(.zoom, step: s * dir, minDistance: 400, maxDistance: 3500) { report.levels.append(l) }
                dir = -dir
                tick("Zoom step \(s)")
            }
        }
        camera.stopAll()
        await camera.rush(to: start)
        progress(1, Task.isCancelled ? "Stopped" : "Done")
        return Task.isCancelled ? nil : report
    }

    /// Drives one axis at one step, then stops, and works out what happened from the readings.
    func measure(_ a: SpeedMap.Axis, step: Int, minDistance: Double, maxDistance: Double) async -> ProbeLevel? {
        // Wait until the camera is still so the last test doesn't leak into this one.
        await waitUntilStill(timeout: 1.5)
        let sent = Date()
        drive(a, step)
        let origin = samples.value.last?.pose
        // On a slow link (a VPN) readings can be a quarter of a second apart: hold long enough that the steady
        // half of the hold still gets at least six of them.
        let interval = max(readInterval, 0.02)
        let longEnough = max(minHold, interval * 14)
        let longest = max(maxHold, longEnough + 0.5)
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 50_000_000)
            let held = Date().timeIntervalSince(sent)
            let moved = origin.flatMap { o in samples.value.last.map { abs(MoveTrace.coord($0.pose, a) - MoveTrace.coord(o, a)) } } ?? 0
            if held >= longest || (moved >= maxDistance && held >= minHold) || (held >= longEnough && moved >= minDistance) { break }
        }
        let stopped = Date()
        camera.stopAll()
        await waitUntilStill(timeout: 2)
        let all = samples.value
        return Self.analyze(a, step: step, sent: sent, stopped: stopped, samples: all, window: max(0.25, interval * 3))
    }

    private func drive(_ a: SpeedMap.Axis, _ step: Int) {
        switch a {
        case .pan: camera.drive(panSpeed: step, tiltSpeed: 0, zoomSpeed: 0)
        case .tilt: camera.drive(panSpeed: 0, tiltSpeed: step, zoomSpeed: 0)
        case .zoom: camera.drive(panSpeed: 0, tiltSpeed: 0, zoomSpeed: step)
        }
    }

    private func waitUntilStill(timeout: Double) async {
        let until = Date().addingTimeInterval(timeout)
        var lastPose: Pose?
        var stillSince: Date?
        while !Task.isCancelled, Date() < until {
            try? await Task.sleep(nanoseconds: 60_000_000)
            let p = samples.value.last?.pose
            if let p, let l = lastPose, abs(p.pan - l.pan) <= 1, abs(p.tilt - l.tilt) <= 1, abs(p.zoom - l.zoom) <= 4 {
                if stillSince == nil { stillSince = Date() }
                if Date().timeIntervalSince(stillSince!) >= 0.25 { return }
            } else {
                stillSince = nil
            }
            lastPose = p
        }
    }

    /// Steady speed from the second half of the hold, ramp time from the first readings, wobble from the
    /// spread of short-window speeds, coast from what happened after the stop.
    static func analyze(_ a: SpeedMap.Axis, step: Int, sent: Date, stopped: Date, samples all: [(t: Date, pose: Pose)],
                        window: Double = 0.25) -> ProbeLevel? {
        let during = all.filter { $0.t >= sent && $0.t <= stopped }
        guard during.count >= 3 else { return nil }
        let hold = stopped.timeIntervalSince(sent)
        let steady = during.filter { $0.t.timeIntervalSince(sent) >= hold * 0.45 }
        guard steady.count >= 3 else { return nil }
        // Least-squares slope of position against time.
        let ts = steady.map { $0.t.timeIntervalSince(sent) }, xs = steady.map { MoveTrace.coord($0.pose, a) }
        let mt = ts.reduce(0, +) / Double(ts.count), mx = xs.reduce(0, +) / Double(xs.count)
        var num = 0.0, den = 0.0
        for (t, x) in zip(ts, xs) { num += (t - mt) * (x - mx); den += (t - mt) * (t - mt) }
        let speed = den > 0 ? num / den : 0
        var level = ProbeLevel(axis: a, step: abs(step), speed: abs(speed), rampTime: hold, wobble: 0, coast: 0)
        guard abs(speed) > 0.5 else { level.speed = 0; return level }
        // Short-window speeds (about 0.25 s) through the steady part.
        var windowSpeeds: [Double] = []
        var j = 0
        for i in steady.indices {
            while j < steady.count && steady[j].t.timeIntervalSince(steady[i].t) < window { j += 1 }
            guard j < steady.count else { break }
            windowSpeeds.append((xs[j] - xs[i]) / steady[j].t.timeIntervalSince(steady[i].t))
        }
        if windowSpeeds.count >= 2 {
            let m = windowSpeeds.reduce(0, +) / Double(windowSpeeds.count)
            let v = windowSpeeds.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(windowSpeeds.count)
            level.wobble = v.squareRoot() / max(abs(m), 1e-6) * 100
        }
        // Ramp: first moment the short-window speed reaches 90% of steady.
        for i in during.indices {
            guard let k = during.firstIndex(where: { $0.t.timeIntervalSince(during[i].t) >= 0.1 }) else { break }
            let v = (MoveTrace.coord(during[k].pose, a) - MoveTrace.coord(during[i].pose, a)) / during[k].t.timeIntervalSince(during[i].t)
            if abs(v) >= abs(speed) * 0.9 { level.rampTime = during[k].t.timeIntervalSince(sent); break }
        }
        // Coast: from where it was predicted to be at the stop command, to where it came to rest.
        let atStop = mx + speed * (stopped.timeIntervalSince(sent) - mt)
        if let rest = all.last, rest.t > stopped {
            level.coast = abs(MoveTrace.coord(rest.pose, a) - atStop)
        }
        return level
    }
}

extension PTZCamera {
    /// Straight to `pose` at top speed and wait until it's there (off-air repositioning for the motion test).
    func rush(to pose: Pose, timeout: TimeInterval = 10) async {
        moveAbsolute(to: pose, speed: 24)
        let started = Date()
        var last: Pose?
        var still = 0
        while !Task.isCancelled, Date().timeIntervalSince(started) < timeout {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let p = await readPose() else { continue }
            if MotionMath.isOnTarget(p, pose, tolerance: 4) { return }
            still = (p == last) ? still + 1 : 0
            last = p
            if still >= 6 { return }
        }
    }
}
