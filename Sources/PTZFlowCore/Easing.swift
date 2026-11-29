import Foundation

/// Easing curves for programmed camera moves. `value(t)` maps progress 0...1 to position 0...1.
public enum Easing: String, Codable, CaseIterable, Sendable {
    case linear
    case easeInOut
    case gentle
    case drift
    case silk
    case swift

    public var label: String {
        switch self {
        case .linear: return "Linear"
        case .easeInOut: return "Ease in-out"
        case .gentle: return "Gentle S-curve"
        case .drift: return "Slow drift"
        case .silk: return "Silk"
        case .swift: return "Swift (faster, soft landing)"
        }
    }

    public func value(_ t: Double) -> Double {
        let t = min(max(t, 0), 1)
        switch self {
        case .linear:
            return t
        case .easeInOut: // cubic
            return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
        case .gentle: // smootherstep: zero velocity and acceleration at both ends
            return t * t * t * (t * (t * 6 - 15) + 10)
        case .drift: // sine
            return -(cos(Double.pi * t) - 1) / 2
        case .silk: // 7th-order: zero velocity, acceleration and jerk at both ends, so no "kick" leaving or arriving
            let t4 = t * t * t * t
            return t4 * (35 + t * (-84 + t * (70 - 20 * t)))
        case .swift:
            // Speeds up smoothly over the first 30%, cruises, then slows smoothly over the last 30%. Its top
            // speed is far lower than Silk's for the same time (1.4x the average instead of 2.2x), and it
            // doesn't spend the last second barely moving, so the same move feels quicker and lands cleanly.
            let a = 0.3, vmax = 1 / (1 - a)
            func rampUp(_ x: Double) -> Double { vmax * (x / 2 - a / (2 * Double.pi) * sin(Double.pi * x / a)) }
            if t < a { return rampUp(t) }
            if t > 1 - a { return 1 - rampUp(1 - t) }
            return vmax * (a / 2 + (t - a))
        }
    }

    /// d(value)/dt, used as the velocity feed-forward for a move.
    public func slope(_ t: Double) -> Double {
        let h = 1e-4
        let a = max(t - h, 0), b = min(t + h, 1)
        guard b > a else { return 0 }
        return (value(b) - value(a)) / (b - a)
    }
}
