import Foundation

/// How the camera's zoom position relates to magnification.
///
/// Zoom position units are far from even: on a Sony-style 20x block (BirdDog X1) the first third of the range
/// only reaches about 2x, and the last third covers 8x to 20x. Treating the units as even is what made a move
/// zoom in too early, push the subject toward the edge of the frame, and then swing it back at the end.
/// The table is the usual Sony 20x block table; it is approximate for any one lens, which is fine here because
/// it only shapes the path, it doesn't decide where the move ends.
public enum Lens {
    /// (zoom position, magnification), rising.
    static let table: [(zoom: Double, mag: Double)] = [
        (0, 1), (5793, 2), (8291, 3), (9768, 4), (10781, 5), (11539, 6), (12141, 7), (12641, 8), (13069, 9),
        (13446, 10), (13783, 11), (14089, 12), (14368, 13), (14624, 14), (14858, 15), (15073, 16), (15270, 17),
        (15452, 18), (15618, 19), (16384, 20),
    ]

    public static var maxZoom: Double { table[table.count - 1].zoom }
    public static var maxMagnification: Double { table[table.count - 1].mag }

    /// Magnification at a zoom position (1 = widest). Smooth between table points (even in log terms).
    public static func magnification(zoom: Double) -> Double {
        let z = min(max(zoom, 0), maxZoom)
        for i in 1..<table.count where z <= table[i].zoom {
            let a = table[i - 1], b = table[i]
            let f = (z - a.zoom) / (b.zoom - a.zoom)
            return exp(log(a.mag) + f * (log(b.mag) - log(a.mag)))
        }
        return maxMagnification
    }

    /// The zoom position for a magnification (the exact inverse of `magnification(zoom:)`).
    public static func zoom(magnification m: Double) -> Double {
        let lm = log(min(max(m, 1), maxMagnification))
        for i in 1..<table.count where lm <= log(table[i].mag) {
            let a = table[i - 1], b = table[i]
            let f = (lm - log(a.mag)) / (log(b.mag) - log(a.mag))
            return a.zoom + f * (b.zoom - a.zoom)
        }
        return maxZoom
    }
}

/// The path a move takes, planned in terms of the picture instead of raw camera units.
///
/// The framing (where the shot points, and how wide it is) travels in a straight line from the start shot to
/// the end shot. Because pan, tilt and the width of the shot all share one progress value `u`, everything in
/// the picture slides in a straight line from where it is in the start shot to where it is in the end shot:
/// nothing drifts sideways, toward an edge, or past its end position and back.
///
/// How fast `u` advances is chosen so the zoom feels even (the same factor of zoom every second); that only
/// changes timing along the line, never the line itself.
public struct FramePath: Sendable {
    public let from: Pose
    public let to: Pose
    /// Shot width (1 / magnification) at the start and end.
    let w0: Double
    let w1: Double
    /// Zoom changes enough to plan it by shot width; otherwise every axis is simply linear.
    let byFraming: Bool

    /// Journeys shorter than this (camera units) are treated as "this axis doesn't move".
    public static let minPanTilt = 24
    public static let minZoom = 200

    public init(from: Pose, to: Pose) {
        self.from = from
        self.to = to
        w0 = 1 / Lens.magnification(zoom: Double(from.zoom))
        w1 = 1 / Lens.magnification(zoom: Double(to.zoom))
        byFraming = abs(to.zoom - from.zoom) >= Self.minZoom && abs(log(w1 / w0)) > 0.02
    }

    /// Path progress (0...1) for time progress `s` (0...1, already eased).
    public func u(_ s: Double) -> Double {
        let s = min(max(s, 0), 1)
        guard byFraming else { return s }
        let w = w0 * pow(w1 / w0, s)
        return (w - w0) / (w1 - w0)
    }

    /// The camera position (fractional units) at path progress `u`.
    public func point(u: Double) -> (pan: Double, tilt: Double, zoom: Double) {
        let u = min(max(u, 0), 1)
        let pan = Double(from.pan) + u * Double(to.pan - from.pan)
        let tilt = Double(from.tilt) + u * Double(to.tilt - from.tilt)
        let zoom: Double
        if byFraming {
            zoom = Lens.zoom(magnification: 1 / (w0 + u * (w1 - w0)))
        } else {
            zoom = Double(from.zoom) + u * Double(to.zoom - from.zoom)
        }
        return (pan, tilt, zoom)
    }

    /// The camera position at time progress `s`.
    public func point(time s: Double) -> (pan: Double, tilt: Double, zoom: Double) { point(u: u(s)) }

    /// How far along the path each axis of a measured position is, in path progress (pan, tilt, zoom).
    /// Nil for an axis that barely moves in this move.
    public func progress(of m: Pose) -> [Double?] {
        func linear(_ a: Int, _ b: Int, _ x: Int, _ minimum: Int) -> Double? {
            abs(b - a) < minimum ? nil : Double(x - a) / Double(b - a)
        }
        let zoom: Double?
        if byFraming {
            zoom = (1 / Lens.magnification(zoom: Double(m.zoom)) - w0) / (w1 - w0)
        } else {
            zoom = linear(from.zoom, to.zoom, m.zoom, Self.minZoom)
        }
        return [linear(from.pan, to.pan, m.pan, Self.minPanTilt), linear(from.tilt, to.tilt, m.tilt, Self.minPanTilt), zoom]
    }
}
