import Foundation

/// What each speed step really does on this camera, learned by watching it move.
///
/// A PTZ head's speed steps aren't linear (zoom especially: step 1 can already be quick and the top steps
/// bunch together), so a single "units per step" number makes every move wrong in a different way. This
/// keeps a measured speed for a set of anchor steps on each axis and interpolates between them. It starts
/// from the calibration guess and is corrected from real readings during every move, so moves get better
/// on their own ("self-healing") and the result is saved for the next time the app opens.
public struct SpeedMap: Codable, Equatable, Sendable {
    public enum Axis: Int, CaseIterable, Sendable { case pan, tilt, zoom }

    public static let panTiltAnchors: [Int] = [1, 2, 3, 4, 6, 8, 12, 16, 24, 32, 48, 64, 96, 128, 192, 255]
    public static let zoomAnchors: [Int] = Array(1...15)

    /// Measured speed (position units per second) at each anchor step.
    public var pan: [Double]
    public var tilt: [Double]
    public var zoom: [Double]
    /// How many readings have gone into each axis (for display and for trusting it).
    public var samples: [Int] = [0, 0, 0]
    /// The camera's "speed by zoom" setting, as the motion test measured it. nil until measured (no effect).
    public var zoomSlowdown: ZoomSlowdown?
    /// The fastest the zoom can run at each position in `zoomPositions`, as a share of the table's top speed.
    /// The BirdDog's zoom has a lower top speed toward telephoto: there the fast steps all run at about that
    /// cap, while the slow steps (under it) are hardly affected. nil = the built-in estimate.
    /// (0.11.6 kept a plain slowdown factor under `zoomFalloff`; that model was wrong and is no longer read.)
    public var zoomCap: [Double]?
    /// How far ahead (seconds at the zoom's measured speed, counted from its latest reading) the zoom is told
    /// to stop. Learned after every move from where the zoom really ended. nil = `defaultZoomStopLead`.
    /// (0.14.2: the zoom stops within about 0.1 s of the command; the pan/tilt rule of lag + 0.3 s coast
    /// stopped it 300–450 units short.)
    public var zoomStopLead: Double?
    /// The same for zoom-outs (0.15.5). Toward wide the zoom runs fast and coasts further: on 12-09 one lead
    /// for both left zoom-outs 150–295 past while zoom-ins already stopped 40–95 short.
    /// nil = `zoomStopLead`.
    public var zoomStopLeadOut: Double?
    public static let defaultZoomStopLead = 0.1
    /// Zoom-outs coast further; on the church's X1 Ultra the learned lead settled near 0.25 s (12-09).
    public static let defaultZoomStopLeadOut = 0.25

    /// Zoom positions where `zoomCap` is kept (every 2048, wide end to tele end).
    public static let zoomPositions: [Double] = stride(from: 0.0, through: 16384, by: 2048).map { $0 }
    /// Measured on the church's BirdDog X1 Ultra from move records (2026-12-06): steps 13-15 reach full speed up
    /// to the middle of the range, about 65% of it at 12288, a third at 14336 and a quarter at the tele end,
    /// while step 1 runs at nearly its full speed (about 650 of 700 units/s) all the way to tele.
    public static let defaultZoomCap: [Double] = [1, 1, 1, 1, 1, 0.9, 0.65, 0.33, 0.25]

    /// Pan and tilt at the same step move slower when zoomed in, so the picture moves at about the same pace.
    /// The table above holds the speeds zoomed out (where the motion test measures them).
    public struct ZoomSlowdown: Codable, Equatable, Sendable {
        /// Zoom position where the table was measured.
        public var zoomedOut: Int
        /// Zoom position of the second measurement.
        public var zoomedIn: Int
        /// Pan speed at `zoomedIn` as a share of the speed at `zoomedOut` (0.47 = 53% slower).
        public var factor: Double

        public init(zoomedOut: Int, zoomedIn: Int, factor: Double) {
            self.zoomedOut = zoomedOut
            self.zoomedIn = zoomedIn
            self.factor = factor
        }
    }

    public init(calibration c: MotionCalibration = MotionCalibration()) {
        pan = Self.panTiltAnchors.map { Double($0) * c.panUnitsPerSecondPerStep }
        tilt = Self.panTiltAnchors.map { Double($0) * c.tiltUnitsPerSecondPerStep }
        zoom = Self.zoomAnchors.map { Double($0) * c.zoomUnitsPerSecondPerStep }
    }

    public static func anchors(_ a: Axis) -> [Int] { a == .zoom ? zoomAnchors : panTiltAnchors }
    public static func limit(_ a: Axis) -> Double { a == .zoom ? 15 : 255 }

    public func values(_ a: Axis) -> [Double] {
        switch a {
        case .pan: return pan
        case .tilt: return tilt
        case .zoom: return zoom
        }
    }

    /// Replaces an axis's table (for example with the motion test's measurements).
    public mutating func setValues(_ a: Axis, _ v: [Double]) {
        guard v.count == Self.anchors(a).count else { return }
        set(a, v)
    }

    /// A table whose top steps all have (almost) the same speed, which an older motion test saved when it
    /// hadn't measured the fast steps. Rebuilds that tail in proportion to the step from the last real rise.
    public func repairingFlatTail() -> SpeedMap {
        var out = self
        for a in [Axis.pan, .tilt] {
            let xs = Self.anchors(a).map(Double.init)
            var ys = values(a)
            guard let k = (1..<ys.count).last(where: { ys[$0] > ys[$0 - 1] * 1.02 }), k < ys.count - 1 else { continue }
            // Only repair a real plateau: the top step barely faster than the last real rise.
            guard ys[ys.count - 1] < ys[k] * 1.5 else { continue }
            for i in (k + 1)..<ys.count { ys[i] = ys[k] * xs[i] / xs[k] }
            out.set(a, ys)
        }
        return out
    }

    /// Multiplies every speed on an axis (the whole table was off by the same factor).
    public mutating func scale(_ a: Axis, by factor: Double) {
        guard factor.isFinite, factor > 0 else { return }
        set(a, values(a).map { $0 * factor })
    }

    private mutating func set(_ a: Axis, _ v: [Double]) {
        switch a {
        case .pan: pan = v
        case .tilt: tilt = v
        case .zoom: zoom = v
        }
    }

    /// Units per second for a (fractional, signed) step.
    public func speed(_ a: Axis, step: Double) -> Double {
        let s = abs(step)
        guard s > 0 else { return 0 }
        let xs = Self.anchors(a).map(Double.init), ys = values(a)
        let out: Double
        if s <= xs[0] {
            out = ys[0] * s / xs[0]
        } else if s >= xs[xs.count - 1] {
            out = ys[ys.count - 1]
        } else {
            let i = xs.lastIndex { $0 <= s } ?? 0
            let f = (s - xs[i]) / (xs[i + 1] - xs[i])
            out = ys[i] + f * (ys[i + 1] - ys[i])
        }
        return step < 0 ? -out : out
    }

    /// The (fractional, signed) step that gives `unitsPerSecond`, capped at the axis's top step.
    public func step(_ a: Axis, for unitsPerSecond: Double) -> Double {
        let v = abs(unitsPerSecond)
        guard v > 0, v.isFinite else { return 0 }
        let xs = Self.anchors(a).map(Double.init), ys = values(a)
        let out: Double
        if v <= ys[0] {
            out = xs[0] * v / max(ys[0], 1e-9)
        } else if v >= ys[ys.count - 1] {
            out = xs[xs.count - 1]
        } else {
            let i = ys.lastIndex { $0 <= v } ?? 0
            let span = ys[i + 1] - ys[i]
            let f = span > 0 ? (v - ys[i]) / span : 0
            out = xs[i] + f * (xs[i + 1] - xs[i])
        }
        return unitsPerSecond < 0 ? -out : out
    }

    /// Pan/tilt speed at `zoom` as a share of the table's speed. A lens's field of view narrows by about the
    /// same share for every step of zoom, so the slowdown is taken as exponential in the zoom position.
    public func panTiltFactor(atZoom zoom: Double) -> Double {
        guard let z = zoomSlowdown, z.factor > 0, z.zoomedIn != z.zoomedOut, abs(z.factor - 1) > 0.05 else { return 1 }
        let x = (zoom - Double(z.zoomedOut)) / Double(z.zoomedIn - z.zoomedOut)
        return min(max(pow(z.factor, x), 0.15), 1.5)
    }

    /// The zoom's top speed (units/s) with the lens at `zoom`.
    public func zoomTopSpeed(atZoom zoom: Double) -> Double {
        let xs = Self.zoomPositions
        let ys = (zoomCap?.count == xs.count ? zoomCap : nil) ?? Self.defaultZoomCap
        let z = min(max(zoom, xs[0]), xs[xs.count - 1])
        let i = min(Int(z / 2048), xs.count - 2)
        let f = (z - xs[i]) / (xs[i + 1] - xs[i])
        return min(max(ys[i] + f * (ys[i + 1] - ys[i]), 0.05), 1) * topZoomSpeed
    }

    var topZoomSpeed: Double { max(zoom.max() ?? 1, 1) }

    /// Folds in one zoom observation near zoom position `zoom`: held at `step`, it really ran at `measured`
    /// units/s. Only what says something about the cap is used: a step at or over the cap shows the cap, and a
    /// step clearly slower than its table speed shows a cap below it.
    public mutating func learnZoomCap(at zoom: Double, step: Int, measured: Double, weight: Double = 0.3) {
        let m = abs(measured)
        guard m.isFinite, m > 0, step != 0 else { return }
        let base = abs(speed(.zoom, step: Double(step)))
        let cap = zoomTopSpeed(atZoom: zoom)
        guard base > cap * 1.05 || m < base * 0.85 || m > cap * 1.05 else { return }
        let target = min(m, base)
        let xs = Self.zoomPositions
        var ys = (zoomCap?.count == xs.count ? zoomCap : nil) ?? Self.defaultZoomCap
        let z = min(max(zoom, xs[0]), xs[xs.count - 1])
        let i = min(Int(z / 2048), xs.count - 2)
        let f = (z - xs[i]) / (xs[i + 1] - xs[i])
        let delta = weight * (target - cap) / topZoomSpeed
        ys[i] = min(max(ys[i] + delta * (1 - f), 0.05), 1)
        ys[i + 1] = min(max(ys[i + 1] + delta * f, 0.05), 1)
        zoomCap = ys
    }

    /// Units per second for `step` with the lens at `zoom`: pan and tilt allow for the camera's speed by zoom,
    /// zoom for its lower top speed near telephoto.
    public func speed(_ a: Axis, step: Double, zoom: Double) -> Double {
        guard a == .zoom else { return speed(a, step: step) * panTiltFactor(atZoom: zoom) }
        let v = speed(a, step: step)
        return v < 0 ? -min(-v, zoomTopSpeed(atZoom: zoom)) : min(v, zoomTopSpeed(atZoom: zoom))
    }

    /// The step that gives `unitsPerSecond` with the lens at `zoom`. For zoom, asking for more than the cap gets
    /// the slowest step that reaches it (a faster one would go no faster there).
    public func step(_ a: Axis, for unitsPerSecond: Double, zoom: Double) -> Double {
        guard a == .zoom else { return step(a, for: unitsPerSecond / panTiltFactor(atZoom: zoom)) }
        let cap = zoomTopSpeed(atZoom: zoom)
        let v = min(abs(unitsPerSecond), cap * 0.999)
        return unitsPerSecond < 0 ? -step(a, for: v) : step(a, for: v)
    }

    /// Folds in one observation: the axis was held at `step` and really moved at `measured` units/second.
    /// The two anchors around that step move toward it by `weight` (shared by how close each one is).
    public mutating func learn(_ a: Axis, step: Int, measured: Double, weight: Double = 0.25) {
        let s = Double(abs(step))
        guard s > 0, measured.isFinite else { return }
        let predicted = abs(speed(a, step: s))
        guard predicted > 0 else { return }
        let ratio = min(max(abs(measured) / predicted, 0.25), 4)
        let xs = Self.anchors(a).map(Double.init)
        var ys = values(a)
        if s <= xs[0] {
            ys[0] *= 1 + weight * (ratio - 1)
        } else if s >= xs[xs.count - 1] {
            ys[ys.count - 1] *= 1 + weight * (ratio - 1)
        } else {
            let i = xs.lastIndex { $0 <= s } ?? 0
            let f = (s - xs[i]) / (xs[i + 1] - xs[i])
            ys[i] *= 1 + weight * (1 - f) * (ratio - 1)
            ys[i + 1] *= 1 + weight * f * (ratio - 1)
        }
        // Faster steps must never be slower: keep the table rising so it can be inverted.
        for i in 1..<ys.count where ys[i] < ys[i - 1] * 1.01 { ys[i] = ys[i - 1] * 1.01 }
        set(a, ys)
        samples[a.rawValue] += 1
    }
}
