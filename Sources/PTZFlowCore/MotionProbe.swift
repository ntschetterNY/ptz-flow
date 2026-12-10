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
    /// The zoom's top speed at each of SpeedMap.zoomPositions as a share of its mid-range top speed (from one
    /// zoom run at the fastest step to the tele end). nil if not measured.
    public var zoomCap: [Double]?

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
        if let f = zoomCap, f.count == SpeedMap.zoomPositions.count { map.zoomCap = f }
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
        if let f = zoomCap, let tele = f.last, tele < 0.85 {
            let i = f.firstIndex { $0 < 0.9 } ?? f.count - 1
            out.append(String(format: "Zoom has a lower top speed near telephoto: past zoom %d the fast steps get slower, and at the tele end the fastest it goes is %.0f%% of its mid-range top speed. Slow steps are hardly affected. PTZ Flow allows for that when it picks a zoom speed and decides when to stop.", Int(SpeedMap.zoomPositions[max(i - 1, 0)]), tele * 100))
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
        if let f = zoomCap {
            lines += ["", "Zoom top speed by zoom position (share of the fastest step's speed):"]
            for (z, v) in zip(SpeedMap.zoomPositions, f) { lines.append(String(format: "zoom %5d  %4.2f", Int(z), v)) }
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
    /// Whether to measure how the zoom's top speed drops toward telephoto (one zoom run, about 6 s).
    public var measureZoomFalloff = true
    /// Step for that run: the fastest, since the slow steps hardly change near tele.
    public var falloffStep = 15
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

        let total = Double(panSteps.count + tiltSteps.count + zoomSteps.count + 5)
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
        // Zoom top speed by position: the fastest step from the wide side to the tele end. The BirdDog's zoom
        // can't run as fast toward telephoto, which the step sweep above (done mid-range) can't see.
        if measureZoomFalloff && !Task.isCancelled {
            // Reach the wide side with zoom drives, not an absolute zoom: during a zoom direct the BirdDog
            // reports the target as its position at once, so the sweep used to start while the lens was still
            // travelling wide and recorded nothing (found on the camera, 2026-12-09).
            camera.drive(panSpeed: 0, tiltSpeed: 0, zoomSpeed: -1)
            try? await Task.sleep(nanoseconds: 40_000_000)
            camera.stopAll()
            await waitUntilStill(timeout: 2)
            camera.drive(panSpeed: 0, tiltSpeed: 0, zoomSpeed: -falloffStep)
            let wideFrom = Date()
            while !Task.isCancelled, Date().timeIntervalSince(wideFrom) < 8 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                if let z = samples.value.last?.pose.zoom, z <= 3000 { break }
            }
            camera.stopAll()
            await waitUntilStill(timeout: 2)
            let sent = Date()
            camera.drive(panSpeed: 0, tiltSpeed: 0, zoomSpeed: falloffStep)
            var lastZoom = -1, sameSince = Date()
            while !Task.isCancelled, Date().timeIntervalSince(sent) < 16 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let z = samples.value.last?.pose.zoom else { continue }
                if z >= 16384 - 120 { break }
                if z != lastZoom { lastZoom = z; sameSince = Date() } else if Date().timeIntervalSince(sameSince) > 1.2 { break }
            }
            camera.stopAll()
            let run = samples.value.filter { $0.t >= sent.addingTimeInterval(1.0) }
            // Shares of the table's top speed (what SpeedMap multiplies the cap by), not of the speed around 8192.
            let top = report.levels(.zoom).map(\.speed).max()
            report.zoomCap = Self.falloff(run.map { (t: $0.t.timeIntervalSince(sent), zoom: Double($0.pose.zoom)) }, top: top)
            await waitUntilStill(timeout: 2)
            tick("Zoom toward telephoto")
        }
        camera.stopAll()
        await camera.rush(to: start)
        progress(1, Task.isCancelled ? "Stopped" : "Done")
        return Task.isCancelled ? nil : report
    }

    /// Zoom speed around each SpeedMap.zoomPositions anchor, from readings taken while the zoom ran at one
    /// steady step, as a share of `top` (the speed table's fastest step), or of the speed around 8192 when
    /// `top` is unknown. Anchors below 8192 are 1; ones the run didn't reach keep the last measured share.
    ///
    /// 0.13.5: the share used to be of the speed around 8192 while SpeedMap multiplies it by the table's top
    /// speed. On Nathan's camera the zoom runs ~6,500 u/s around 8192 but the table's step 15 says 4,322, so
    /// every cap came out about a third too low and a zoom to tele finished 0.6 s early.
    static func falloff(_ run: [(t: Double, zoom: Double)], top: Double? = nil) -> [Double]? {
        // 0.14.2: speeds from consecutive readings. A window of readings around each anchor held too few of
        // them at full speed (one every 250 ms at ~4,300 u/s), so the sweep sometimes measured nothing.
        var pairs: [(zoom: Double, speed: Double)] = []
        var kept: [(t: Double, zoom: Double)] = []
        for p in run where p.zoom < 16384 - 40 {
            if let l = kept.last, l.zoom == p.zoom { continue }
            kept.append(p)
        }
        if kept.count >= 2 {
            for n in 1..<kept.count {
                let dt = kept[n].t - kept[n - 1].t
                guard dt >= 0.05, dt <= 0.8 else { continue }
                let v = (kept[n].zoom - kept[n - 1].zoom) / dt
                if v > 0 { pairs.append(((kept[n].zoom + kept[n - 1].zoom) / 2, v)) }
            }
        }
        func speed(around z: Double) -> Double? {
            let near = pairs.filter { abs($0.zoom - z) <= 1024 }.map(\.speed).sorted()
            if !near.isEmpty { return near[near.count / 2] }
            // Nothing right there: the nearest pair on each side, interpolated.
            guard let lo = pairs.filter({ $0.zoom < z }).max(by: { $0.zoom < $1.zoom }),
                  let hi = pairs.filter({ $0.zoom > z }).min(by: { $0.zoom < $1.zoom }), hi.zoom - lo.zoom <= 4096 else { return nil }
            return lo.speed + (hi.speed - lo.speed) * (z - lo.zoom) / (hi.zoom - lo.zoom)
        }
        guard let measured = speed(around: 8192) ?? speed(around: 10240), measured > 0 else { return nil }
        let reference = top.flatMap { $0 > 0 ? $0 : nil } ?? measured
        var out: [Double] = []
        for z in SpeedMap.zoomPositions {
            if z < 8192 { out.append(1); continue }
            if let v = speed(around: z) { out.append(min(max(v / reference, 0.08), 1)) } else { out.append(out.last ?? 1) }
        }
        // The share can only fall toward telephoto; a reading hiccup must not make it rise again.
        for i in 1..<out.count where out[i] > out[i - 1] && SpeedMap.zoomPositions[i] > 8192 { out[i] = out[i - 1] }
        return out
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
        // Judge only NEW readings (0.14.5): with one reading every 250 ms the same one was seen several times
        // and taken for "still", so the next test started while the camera was still moving (no tele sweep,
        // coast measured as 0).
        var lastPose: Pose?
        var seen = samples.value.count
        var stillReadings = 0
        while !Task.isCancelled, Date() < until {
            try? await Task.sleep(nanoseconds: 60_000_000)
            let all = samples.value
            guard all.count > seen, let p = all.last?.pose else { continue }
            seen = all.count
            if let l = lastPose, abs(p.pan - l.pan) <= 1, abs(p.tilt - l.tilt) <= 1, abs(p.zoom - l.zoom) <= 4 {
                stillReadings += 1
                if stillReadings >= 2 { return }
            } else {
                stillReadings = 0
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
