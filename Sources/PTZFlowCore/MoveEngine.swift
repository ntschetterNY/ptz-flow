import Foundation

/// How camera speed steps relate to real movement, and how gently the motion loop is allowed to react.
/// The unit conversions are GUESSES until measured on the real camera (drive at a known step for a known
/// time, read the position back); the app learns them as moves run. The other limits are taste.
public struct MotionCalibration: Codable, Equatable, Sendable {
    /// Which set of default limits this was saved with. When the defaults change (the app got faster or
    /// smoother), an older saved calibration keeps what it has learned about the camera but takes the new limits.
    public static let currentProfile = 3
    public var profile: Int = MotionCalibration.currentProfile
    /// Pan position units per second, per extended speed step (0...255).
    public var panUnitsPerSecondPerStep: Double = 4
    /// Tilt position units per second, per extended speed step (0...255).
    public var tiltUnitsPerSecondPerStep: Double = 4
    /// Zoom position units per second, per extended zoom speed step (0...15).
    public var zoomUnitsPerSecondPerStep: Double = 250
    /// How hard the loop corrects drift between where the camera is and where it should be (per second).
    public var correctionGain: Double = 1.3
    /// Errors smaller than this are left alone, so the loop never "hunts" around the curve.
    public var panTiltDeadband: Double = 6
    public var zoomDeadband: Double = 40
    /// Corrections are capped so they nudge the move instead of fighting it (units per second).
    public var maxPanTiltCorrection: Double = 600
    public var maxZoomCorrection: Double = 2400
    /// How quickly a commanded speed may change (speed steps per second). Full pan speed is reached in
    /// about a quarter of a second, full zoom speed in about the same.
    public var panTiltAcceleration: Double = 1000
    public var zoomAcceleration: Double = 60
    /// Time between asking for the camera's position and getting it back, plus motor lag (seconds).
    /// The loop compares the reading with where the camera *should have been* that long ago.
    public var latency: Double = 0.08
    /// The final exact landing uses the camera's own absolute move at this speed (1 = slowest ... 24).
    public var landingSpeed: Int = 10
    /// Speed used when the camera's position can't be read and it is simply sent to the end point.
    public var blindSpeed: Int = 18
    /// How long the landing may take before giving up (seconds).
    public var landingTimeout: Double = 6
    /// A glide that ends this close (pan/tilt units; zoom allows 8x) is left alone: no landing nudge at all.
    public var settleTolerance: Int = 6
    /// Keep pan, tilt and zoom at the same percentage of their journeys (an axis that gets ahead waits).
    /// Off by default: on the real camera the waiting showed up as the whole shot stopping mid-move and
    /// then lurching to catch up. Each axis still adapts its speed live, so they stay close anyway.
    public var syncAxes: Bool = false
    /// Command rate in Hz (used by tracking and the older shaping helpers).
    public var tickRate: Double = 20
    /// How often a glide may change its speed command (seconds). The camera needs time to reach each new
    /// speed; changing it faster than that stacks changes on top of each other.
    public var holdTime: Double = 0.1
    /// Slowest pan/tilt step a glide uses while moving (the camera's own speed is uneven below this).
    public var minPanTiltStep: Int = 4

    public init() {}

    // A calibration saved by an older version is missing newer fields: fill them in instead of failing
    // (failing would throw away what the app has learned about the camera).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MotionCalibration()
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        profile = v(.profile, 1)
        panUnitsPerSecondPerStep = v(.panUnitsPerSecondPerStep, d.panUnitsPerSecondPerStep)
        tiltUnitsPerSecondPerStep = v(.tiltUnitsPerSecondPerStep, d.tiltUnitsPerSecondPerStep)
        zoomUnitsPerSecondPerStep = v(.zoomUnitsPerSecondPerStep, d.zoomUnitsPerSecondPerStep)
        correctionGain = v(.correctionGain, d.correctionGain)
        panTiltDeadband = v(.panTiltDeadband, d.panTiltDeadband)
        zoomDeadband = v(.zoomDeadband, d.zoomDeadband)
        maxPanTiltCorrection = v(.maxPanTiltCorrection, d.maxPanTiltCorrection)
        maxZoomCorrection = v(.maxZoomCorrection, d.maxZoomCorrection)
        panTiltAcceleration = v(.panTiltAcceleration, d.panTiltAcceleration)
        zoomAcceleration = v(.zoomAcceleration, d.zoomAcceleration)
        latency = v(.latency, d.latency)
        landingSpeed = v(.landingSpeed, d.landingSpeed)
        blindSpeed = v(.blindSpeed, d.blindSpeed)
        landingTimeout = v(.landingTimeout, d.landingTimeout)
        settleTolerance = v(.settleTolerance, d.settleTolerance)
        syncAxes = v(.syncAxes, d.syncAxes)
        tickRate = v(.tickRate, d.tickRate)
        holdTime = v(.holdTime, d.holdTime)
        minPanTiltStep = v(.minPanTiltStep, d.minPanTiltStep)
    }

    /// An older saved calibration brought up to the current limits, keeping only the learned speed conversions.
    public func upgraded() -> MotionCalibration {
        guard profile < Self.currentProfile else { return self }
        var out = MotionCalibration()
        out.panUnitsPerSecondPerStep = panUnitsPerSecondPerStep
        out.tiltUnitsPerSecondPerStep = tiltUnitsPerSecondPerStep
        out.zoomUnitsPerSecondPerStep = zoomUnitsPerSecondPerStep
        return out
    }
}

/// Turns "where the camera should be now, and how fast it should be going" into speed steps.
public enum MotionMath {
    public struct Command: Equatable, Sendable {
        public var panStep: Int
        public var tiltStep: Int
        public var zoomStep: Int
    }

    /// Velocities in speed steps (not yet rounded), before smoothing.
    public struct Velocity: Equatable, Sendable {
        public var pan: Double
        public var tilt: Double
        public var zoom: Double
    }

    /// Target pose and velocity (units per second) at progress `p` of a move.
    public static func target(from: Pose, to: Pose, duration: Double, easing: Easing, progress p: Double)
        -> (pose: Pose, panVelocity: Double, tiltVelocity: Double, zoomVelocity: Double) {
        let pose = from.interpolated(to: to, fraction: easing.value(p))
        let rate = duration > 0 ? easing.slope(p) / duration : 0
        return (pose,
                Double(to.pan - from.pan) * rate,
                Double(to.tilt - from.tilt) * rate,
                Double(to.zoom - from.zoom) * rate)
    }

    /// Feed-forward velocity plus a gentle, capped correction toward the target, in (fractional) speed steps.
    /// How far along its own journey each axis is (0 = start, 1 = end), or nil for an axis that barely moves.
    public static func axisProgress(from: Pose, to: Pose, measured m: Pose) -> [Double?] {
        func f(_ a: Int, _ b: Int, _ x: Int, _ minimum: Int) -> Double? {
            abs(b - a) < minimum ? nil : Double(x - a) / Double(b - a)
        }
        return [f(from.pan, to.pan, m.pan, 24), f(from.tilt, to.tilt, m.tilt, 24), f(from.zoom, to.zoom, m.zoom, 240)]
    }

    /// The planned point for this moment, with pan, tilt and zoom kept at the same percentage of their journeys.
    /// An axis that has got ahead of the slowest one by more than `lead` is held there until the slowest catches
    /// up, so the shot moves as one piece and every axis arrives together.
    public static func coordinated(from: Pose, to: Pose, duration: Double, easing: Easing, progress p: Double,
                                   measured: [Double?]?, lead: Double)
        -> (pose: Pose, panVelocity: Double, tiltVelocity: Double, zoomVelocity: Double, held: Bool) {
        let planned = easing.value(p)
        let rate = duration > 0 ? easing.slope(p) / duration : 0
        var fractions = [planned, planned, planned]
        var rates = [rate, rate, rate]
        var held = false
        // Near the end every axis is almost there and the readings are mostly noise: holding then turns
        // into a visible stop-start, so the last 20% just follows the curve.
        if let measured, planned < 0.8 {
            let known = measured.compactMap { $0 }
            if let slowest = known.min() {
                for i in 0..<3 {
                    guard let mine = measured[i], mine > slowest + lead * 0.5 else { continue }
                    // Wait where it is (never back up: that would make the axes take turns holding each other).
                    let wait = min(slowest + lead, 1)
                    if wait < planned { fractions[i] = max(wait, min(mine, 1)); rates[i] = 0; held = true }
                }
            }
        }
        func axis(_ a: Int, _ b: Int, _ f: Double) -> Int { a + Int((Double(b - a) * f).rounded()) }
        let pose = Pose(pan: axis(from.pan, to.pan, fractions[0]), tilt: axis(from.tilt, to.tilt, fractions[1]),
                        zoom: axis(from.zoom, to.zoom, fractions[2]))
        return (pose, Double(to.pan - from.pan) * rates[0], Double(to.tilt - from.tilt) * rates[1],
                Double(to.zoom - from.zoom) * rates[2], held)
    }

    /// Pan and tilt speeds for the camera's own absolute move, scaled so the shorter axis arrives with the
    /// longer one instead of finishing early (which looks like a dog-leg).
    public static func splitSpeeds(from: Pose, to: Pose, speed: Int) -> (pan: Int, tilt: Int) {
        let top = min(max(speed, 1), 24)
        let dp = Double(abs(to.pan - from.pan)), dt = Double(abs(to.tilt - from.tilt))
        guard dp > 0 || dt > 0 else { return (top, min(top, 21)) }
        if dp >= dt {
            return (top, min(max(Int((Double(top) * dt / dp).rounded()), 1), 21))
        }
        let tilt = min(top, 21)
        return (min(max(Int((Double(tilt) * dp / dt).rounded()), 1), 24), tilt)
    }

    /// The finish: each axis heads for the end point and slows down at a steady rate, so it arrives with
    /// no speed left (no hard stop), and very small gaps close gently instead of overshooting.
    public static func approach(from p: Pose, to t: Pose, calibration c: MotionCalibration) -> Velocity {
        func axis(_ error: Int, decel: Double, deadband: Double, unitsPerStep: Double, limit: Double) -> Double {
            let e = abs(Double(error)) - deadband
            guard e > 0, unitsPerStep > 0 else { return 0 }
            let speed = min((2 * decel * e).squareRoot(), 4 * e) // units per second
            return min(speed / unitsPerStep, limit) * (error > 0 ? 1 : -1)
        }
        let half = Double(c.settleTolerance) / 2
        return Velocity(
            pan: axis(t.pan - p.pan, decel: 0.25 * c.panTiltAcceleration * c.panUnitsPerSecondPerStep,
                      deadband: half, unitsPerStep: c.panUnitsPerSecondPerStep, limit: 255),
            tilt: axis(t.tilt - p.tilt, decel: 0.25 * c.panTiltAcceleration * c.tiltUnitsPerSecondPerStep,
                       deadband: half, unitsPerStep: c.tiltUnitsPerSecondPerStep, limit: 255),
            zoom: axis(t.zoom - p.zoom, decel: 0.25 * c.zoomAcceleration * c.zoomUnitsPerSecondPerStep,
                       deadband: half * 8, unitsPerStep: c.zoomUnitsPerSecondPerStep, limit: 15))
    }

    /// Same finish as `approach`, in position units per second (for use with a SpeedMap).
    public static func approachSpeeds(from p: Pose, to t: Pose, calibration c: MotionCalibration, map: SpeedMap)
        -> (pan: Double, tilt: Double, zoom: Double) {
        func axis(_ error: Int, _ a: SpeedMap.Axis, deadband: Double) -> Double {
            let e = abs(Double(error)) - deadband
            guard e > 0 else { return 0 }
            // Decelerate at a quarter of what the acceleration limit allows near the axis's top speed.
            let top = map.speed(a, step: SpeedMap.limit(a))
            let accel = a == .zoom ? c.zoomAcceleration : c.panTiltAcceleration
            let decel = 0.25 * accel * top / SpeedMap.limit(a)
            let speed = min((2 * decel * e).squareRoot(), 4 * e, top)
            return error > 0 ? speed : -speed
        }
        let half = Double(c.settleTolerance) / 2
        return (axis(t.pan - p.pan, .pan, deadband: half), axis(t.tilt - p.tilt, .tilt, deadband: half),
                axis(t.zoom - p.zoom, .zoom, deadband: half * 8))
    }

    public static func velocity(target: Pose, panVelocity: Double, tiltVelocity: Double, zoomVelocity: Double,
                                measured: Pose?, calibration c: MotionCalibration) -> Velocity {
        var vp = panVelocity, vt = tiltVelocity, vz = zoomVelocity
        if let m = measured {
            vp += correction(Double(target.pan - m.pan), c.panTiltDeadband, c.maxPanTiltCorrection, c.correctionGain)
            vt += correction(Double(target.tilt - m.tilt), c.panTiltDeadband, c.maxPanTiltCorrection, c.correctionGain)
            vz += correction(Double(target.zoom - m.zoom), c.zoomDeadband, c.maxZoomCorrection, c.correctionGain)
        }
        return Velocity(pan: vp / c.panUnitsPerSecondPerStep,
                        tilt: vt / c.tiltUnitsPerSecondPerStep,
                        zoom: vz / c.zoomUnitsPerSecondPerStep)
    }

    /// Same as `velocity`, rounded and clamped to what the camera accepts.
    public static func command(target: Pose, panVelocity: Double, tiltVelocity: Double, zoomVelocity: Double,
                               measured: Pose?, calibration c: MotionCalibration) -> Command {
        let v = velocity(target: target, panVelocity: panVelocity, tiltVelocity: tiltVelocity,
                         zoomVelocity: zoomVelocity, measured: measured, calibration: c)
        return Command(panStep: clampStep(v.pan, 255), tiltStep: clampStep(v.tilt, 255), zoomStep: clampStep(v.zoom, 15))
    }

    static func correction(_ error: Double, _ deadband: Double, _ cap: Double, _ gain: Double) -> Double {
        let e = softDeadzone(error, width: deadband)
        return min(max(gain * e, -cap), cap)
    }

    static func clampStep(_ v: Double, _ limit: Int) -> Int {
        guard v.isFinite else { return 0 }
        return min(max(Int(v.rounded()), -limit), limit)
    }

    /// Close enough to call it "on the end point" (a couple of VISCA units).
    public static func isOnTarget(_ a: Pose, _ b: Pose, tolerance: Int = 2) -> Bool {
        abs(a.pan - b.pan) <= tolerance && abs(a.tilt - b.tilt) <= tolerance && abs(a.zoom - b.zoom) <= tolerance * 8
    }

    public static func isClose(_ a: Pose, _ b: Pose, calibration c: MotionCalibration) -> Bool {
        abs(a.pan - b.pan) <= Int(c.panTiltDeadband * 2) &&
            abs(a.tilt - b.tilt) <= Int(c.panTiltDeadband * 2) &&
            abs(a.zoom - b.zoom) <= Int(c.zoomDeadband * 2)
    }
}

/// Rounds a stream of fractional speeds to whole steps without losing the fraction: the remainder is carried
/// into the next tick. At very slow speeds (a long prayer drift) this averages out to the exact speed
/// instead of sticking on one step and then jumping to the next.
public struct StepDitherer: Sendable {
    private var residual: Double = 0
    public let limit: Int

    public init(limit: Int) { self.limit = limit }

    private var lastOut = 0

    public mutating func next(_ v: Double) -> Int {
        guard v.isFinite else { residual = 0; lastOut = 0; return 0 }
        // Below this the axis simply stops. Anything slower than one step but above it runs at one step:
        // alternating 0 and 1 ("pulsing") is what made the very end of a move judder.
        if abs(v) < 0.3 { residual = 0; lastOut = 0; return 0 }
        // At normal speeds, hold the current step until the wanted speed has really moved on: flipping
        // between neighbouring steps every tick makes some heads stutter.
        if abs(v) >= 6 {
            residual = 0
            if abs(v - Double(lastOut)) < 0.75 { return lastOut }
            lastOut = min(max(Int(v.rounded()), -limit), limit)
            return lastOut
        }
        let wanted = v + residual
        var out = min(max(Int(wanted.rounded()), -limit), limit)
        // Never stop or reverse because of the carried fraction: stay at one step in the wanted direction.
        if out == 0 || (out > 0) != (v > 0) { out = v > 0 ? 1 : -1 }
        residual = min(max(wanted - Double(out), -1), 1)
        lastOut = out
        return out
    }

    public mutating func reset() { residual = 0; lastOut = 0 }
}

/// Smooths speed commands on all three axes: acceleration limit, then dithered rounding.
public struct AxisShaper: Sendable {
    public var pan: SlewLimiter
    public var tilt: SlewLimiter
    public var zoom: SlewLimiter
    private var panSteps = StepDitherer(limit: 255)
    private var tiltSteps = StepDitherer(limit: 255)
    private var zoomSteps = StepDitherer(limit: 15)

    public init(calibration c: MotionCalibration) {
        pan = SlewLimiter(maxRatePerSecond: c.panTiltAcceleration)
        tilt = SlewLimiter(maxRatePerSecond: c.panTiltAcceleration)
        zoom = SlewLimiter(maxRatePerSecond: c.zoomAcceleration)
    }

    public mutating func shape(_ v: MotionMath.Velocity, dt: Double) -> MotionMath.Command {
        let p = pan.step(toward: min(max(v.pan, -255), 255), dt: dt)
        let t = tilt.step(toward: min(max(v.tilt, -255), 255), dt: dt)
        let z = zoom.step(toward: min(max(v.zoom, -15), 15), dt: dt)
        return MotionMath.Command(panStep: panSteps.next(p), tiltStep: tiltSteps.next(t), zoomStep: zoomSteps.next(z))
    }

    public var isAtRest: Bool { abs(pan.value) < 0.5 && abs(tilt.value) < 0.5 && abs(zoom.value) < 0.5 }

    public mutating func reset() {
        pan.reset(); tilt.reset(); zoom.reset()
        panSteps.reset(); tiltSteps.reset(); zoomSteps.reset()
    }
}

/// Picks the speed step for one axis during a glide, changing it as little as possible: no dithering, no
/// flicker between neighbouring steps, and no speeding up straight after slowing down (or the reverse).
public struct SteadyStepper: Sendable {
    public let limit: Int
    /// Slowest step used while moving. The BirdDog's own speed is uneven at pan/tilt steps 1-3 (measured), so a
    /// move starts and stops on step 4 and lets the camera's own half-second ramp make that soft.
    public var minMoving = 1
    /// A change in the opposite sense to the last one (faster after slower, or slower after faster) waits at
    /// least this long, so the speed can't wobble up and down.
    public var reverseGap: Double = 0.35
    public private(set) var step = 0
    private var lastSense = 0
    private var lastChange = -Double.infinity

    public init(limit: Int, minMoving: Int = 1) {
        self.limit = limit
        self.minMoving = max(minMoving, 1)
    }

    /// `wanted` is the fractional step the plan asks for; `now` is seconds since the move started.
    public mutating func next(_ wanted: Double, now: Double) -> Int {
        guard wanted.isFinite else { return step }
        var target = min(max(Int(wanted.rounded()), -limit), limit)
        // Slower than about a third of a step: stop. Between that and one step: one step (never pulse 0/1).
        let floor = Double(minMoving)
        if abs(wanted) < max(0.35, floor / 2) {
            target = 0
        } else if abs(target) < minMoving {
            target = wanted > 0 ? minMoving : -minMoving
        }
        // Stay on the current step until the plan has really moved on (0.6 of a step, or 2% at high steps).
        if target != 0, step != 0, (target > 0) == (step > 0), abs(wanted - Double(step)) < max(0.6, abs(wanted) * 0.02) {
            return step
        }
        guard target != step else { return step }
        let sense = abs(target) > abs(step) ? 1 : -1
        if target != 0, lastSense != 0, sense != lastSense, now - lastChange < reverseGap { return step }
        lastSense = sense
        lastChange = now
        step = target
        return step
    }
}

/// One measurement of how far the camera itself carries the focus while a zoom direct finishes a move: the zoom
/// reading the lens had come to rest on, and the change in focus position from there to the landing.
public struct FocusCarry: Codable, Equatable, Sendable {
    public var zoom: Int
    public var carry: Int

    public init(zoom: Int, carry: Int) {
        self.zoom = zoom
        self.carry = carry
    }
}

/// In manual focus the X1 Ultra moves the focus along with the zoom to hold the subject's distance, and a saved
/// focus position is only right where the zoom direct for that shot puts the lens (the sharp window is about
/// ±10 focus units; measured 12-31). A glide's zoom stops a few hundred units from there, so the focus sent at
/// that moment is the saved one minus what the camera will add while the zoom direct covers the rest. That
/// amount is a straight line in the zoom reading (about -0.25 focus units per zoom unit at the wide shot, -0.53
/// at the pulpit close-up), learned per shot from where the focus really ended after each move.
public enum FocusCarryMath {
    /// Measurements kept per shot.
    public static let kept = 6

    /// The camera's focus change per zoom unit when nothing has been measured yet.
    public static func defaultSlope(atZoom zoom: Int) -> Double {
        let f = min(max((Double(zoom) - 9000) / 6500, 0), 1)
        return -(0.25 + 0.28 * f)
    }

    /// A 16-bit focus difference (focus positions wrap: a close-up at full tele reads just past 0).
    public static func wrap(_ d: Int) -> Int { Int(Int16(truncatingIfNeeded: d)) }

    /// The line through the measurements: its slope and the point it passes through. Nil without measurements.
    public static func line(_ points: [FocusCarry], target: Int) -> (slope: Double, zoom: Double, carry: Double)? {
        guard !points.isEmpty else { return nil }
        let n = Double(points.count)
        let zm = points.reduce(0.0) { $0 + Double($1.zoom) } / n
        let cm = points.reduce(0.0) { $0 + Double($1.carry) } / n
        var slope = defaultSlope(atZoom: target)
        let zs = points.map(\.zoom)
        if points.count >= 2, let lo = zs.min(), let hi = zs.max(), hi - lo >= 100 {
            let sxx = points.reduce(0.0) { $0 + pow(Double($1.zoom) - zm, 2) }
            let sxy = points.reduce(0.0) { $0 + (Double($1.zoom) - zm) * (Double($1.carry) - cm) }
            slope = min(max(sxy / sxx, -1.2), -0.05)
        }
        return (slope, zm, cm)
    }

    /// How far the camera will carry the focus when a zoom direct takes the lens from this reading to the
    /// shot's landing. 0 while nothing has been measured for the shot.
    public static func carry(_ points: [FocusCarry], target: Int, from zoom: Int) -> Double {
        guard let l = line(points, target: target) else { return 0 }
        return l.carry + l.slope * (Double(zoom) - l.zoom)
    }

    /// The zoom reading the lens has where the shot's zoom direct lands it (where nothing is left to carry), so
    /// a glide can stop its zoom right next to it. Nil while nothing has been measured.
    public static func restZoom(_ points: [FocusCarry], target: Int) -> Int? {
        guard let l = line(points, target: target) else { return nil }
        let rest = l.zoom - l.carry / l.slope
        return Int(min(max(rest, Double(target) - 400), Double(target) + 400).rounded())
    }
}

/// Plays moves on a camera: a smooth glide by streaming small speed commands along the easing curve,
/// then a guaranteed landing with the camera's own absolute-position move, so it always ends exactly on the
/// saved end point even when the speed calibration is off.
public final class MoveEngine: @unchecked Sendable {
    public let camera: PTZCamera
    public var calibration: MotionCalibration
    /// Called when a move has measured how fast the camera really goes, so the app can save it.
    public var onCalibrationLearned: (@Sendable (MotionCalibration) -> Void)?
    /// What each speed step really does on this camera, refined by every move.
    public var speedMap: SpeedMap
    /// Called after a move has refined the speed map, so the app can save it.
    public var onSpeedMapLearned: (@Sendable (SpeedMap) -> Void)?
    /// Called after every glide with its full record (commands and readings), so the app can save and judge it.
    public var onTrace: (@Sendable (MoveTrace) -> Void)?
    /// The last glide's record.
    public private(set) var lastTrace: MoveTrace?

    public enum Outcome: Equatable, Sendable {
        case arrived
        case cancelled
        /// Couldn't read the camera's position; the camera was sent straight to the end point instead.
        case sentWithoutFeedback
        /// The camera stopped moving short of the end point.
        case stoppedShort(Pose)
    }

    /// The zoom target of the last zoom direct this engine sent at the end of a glide.
    private var zoomDirectedTo: Int?
    /// What the camera adds to the focus while it finishes each shot's zoom, by the shot's zoom target.
    public var focusCarry: [Int: [FocusCarry]] = [:]
    /// Called when a move has added a measurement to `focusCarry`, so the app can save it.
    public var onFocusCarryLearned: (@Sendable ([Int: [FocusCarry]]) -> Void)?
    /// The focus sent ahead of this move's zoom direct: for which shot, from which zoom reading, what, and when.
    private var focusPull: (target: Int, zoom: Int, sent: Int, at: Date)?
    /// Focus readings this close to the saved focus count as there (measured 12-31 at the wide shot: full
    /// sharpness within about ±5 focus units, clearly soft at ±10).
    public static let focusTolerance = 5

    public init(camera: PTZCamera, calibration: MotionCalibration = MotionCalibration(), speedMap: SpeedMap? = nil) {
        self.camera = camera
        self.calibration = calibration
        self.speedMap = speedMap ?? SpeedMap(calibration: calibration)
    }

    /// Runs a whole move. Most moves are just "go to the end point"; a start point (A) is optional.
    @discardableResult
    /// `focus` is the shot's saved focus position: it is sent the moment the glide's zoom has come to rest, just
    /// ahead of the zoom direct that finishes the zoom, so the focus pull happens while pan and tilt are still
    /// finishing. Call `settleFocus(on:)` afterwards to check it.
    /// `zoomDone` is called once, as soon as the glide's zoom has stopped (pan and tilt may still be finishing).
    public func perform(_ move: Move, focus: Int? = nil, progress: @escaping @Sendable (Double) -> Void = { _ in },
                        zoomDone: @escaping @Sendable () -> Void = {}) async -> Outcome {
        focusPull = nil
        if move.motion == .camera {
            let outcome = await cameraMove(to: move.end, speed: move.cameraSpeed, progress: progress)
            progress(1)
            return outcome
        }
        guard var current = await readPose() else {
            camera.moveAbsolute(to: move.end, speed: calibration.blindSpeed)
            progress(1)
            return .sentWithoutFeedback
        }
        if let start = move.start, !MotionMath.isClose(current, start, calibration: calibration) {
            await glide(from: current, to: start, duration: Self.repositionTime(current, start), easing: .swift) { _ in }
            if Task.isCancelled { camera.stopAll(); return .cancelled }
            current = await readPose() ?? start
        }
        let glideStart = current
        zoomDirectedTo = nil
        // The zoom is driven to the reading the lens has where this shot's zoom direct lands it, which is not the
        // target's own number (a zoom direct to 9269 rests at a reading of 9122 on the X1 Ultra). Until 0.15.10
        // the drive aimed at the target, so a second recall of the shot the camera was already on zoomed 147
        // units past the first landing and stayed there, and the saved focus was soft (seen 12-31).
        //
        // A zoom that reads as the target itself is resting on that zoom direct (the camera answers with about
        // the target until the zoom is next driven, also after the app has been restarted): nothing to drive.
        var aim = move.end
        if abs(current.zoom - move.end.zoom) <= 16 {
            aim.zoom = current.zoom
        } else if let rest = FocusCarryMath.restZoom(focusCarry[move.end.zoom] ?? [], target: move.end.zoom) {
            aim.zoom = rest
        }
        if !MotionMath.isClose(current, aim, calibration: calibration) {
            await glide(from: current, to: aim, duration: move.duration, easing: move.easing, progress: progress,
                        zoomDone: zoomDone, zoomTarget: move.end.zoom, focus: focus)
        } else {
            finishZoom(at: current.zoom, on: move.end.zoom, focus: focus)
        }
        if Task.isCancelled { camera.stopAll(); return .cancelled }
        let outcome = await settle(on: move.end, from: glideStart)
        progress(1)
        return outcome
    }

    /// A smooth move from wherever the camera is to `pose` (used by "Go").
    @discardableResult
    public func moveTo(_ pose: Pose, duration: Double? = nil, easing: Easing = .swift,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async -> Outcome {
        var move = Move(id: "go", name: "Go", end: pose, duration: 0, easing: easing)
        if let current = await readPose() {
            move.duration = duration ?? Self.repositionTime(current, pose)
        }
        return await perform(move, progress: progress)
    }

    /// Parks the camera for the week: tilts all the way down (lens facing the floor, away from dust) and zooms
    /// all the way out. Drives until the camera stops moving on its limits, then stops. Returns where it ended.
    @discardableResult
    /// Always full speed: it ignores every speed and smoothing setting.
    public func park(timeout: TimeInterval = 20) async -> Pose? {
        let started = Date()
        var last = await camera.readPose()
        var still = 0
        var lastReading = Date()
        camera.drive(panSpeed: 0, tiltSpeed: -255, zoomSpeed: -15)
        while !Task.isCancelled, Date().timeIntervalSince(started) < timeout {
            try? await Task.sleep(nanoseconds: 120_000_000)
            camera.drive(panSpeed: 0, tiltSpeed: -255, zoomSpeed: -15) // repeated in case a UDP packet was lost
            guard let p = await camera.readPose() else {
                // No position replies: a full-speed tilt and zoom finish well within 6 s, so stop then.
                if Date().timeIntervalSince(lastReading) > 6 { break }
                continue
            }
            lastReading = Date()
            if let l = last, abs(p.tilt - l.tilt) <= 1, abs(p.zoom - l.zoom) <= 4 {
                still += 1
            } else {
                still = 0
            }
            last = p
            if still >= 4 { break } // both axes have sat at their limits for about half a second
        }
        camera.stopAll()
        return await readPose() ?? last
    }

    /// The camera's own move to `pose`, like a preset recall: pan and tilt speeds are split so both arrive
    /// together, zoom goes at the lens's own speed. Waits until it's there.
    @discardableResult
    public func cameraMove(to pose: Pose, speed: Int, timeout: TimeInterval = 30,
                           progress: @escaping @Sendable (Double) -> Void = { _ in }) async -> Outcome {
        guard let from = await readPose() else {
            camera.moveAbsolute(to: pose, speed: speed)
            return .sentWithoutFeedback
        }
        let s = MotionMath.splitSpeeds(from: from, to: pose, speed: speed)
        camera.moveAbsolute(to: pose, panSpeed: s.pan, tiltSpeed: s.tilt)
        let started = Date()
        var last: Pose?
        var still = 0
        let total = max(Double(abs(pose.pan - from.pan) + abs(pose.tilt - from.tilt)) + Double(abs(pose.zoom - from.zoom)) / 8, 1)
        while !Task.isCancelled, Date().timeIntervalSince(started) < timeout {
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let p = await camera.readPose() else { continue }
            let left = Double(abs(pose.pan - p.pan) + abs(pose.tilt - p.tilt)) + Double(abs(pose.zoom - p.zoom)) / 8
            progress(min(max(1 - left / total, 0), 0.99))
            if MotionMath.isOnTarget(p, pose, tolerance: calibration.settleTolerance) { return .arrived }
            still = (p == last) ? still + 1 : 0
            last = p
            if still >= 8 { return .stoppedShort(p) } // stopped moving for 0.8 s short of the point
        }
        return Task.isCancelled ? .cancelled : .stoppedShort(last ?? pose)
    }

    /// Straight to `pose` at the camera's top speed, no easing (used by Turn On). Waits until it's there.
    @discardableResult
    public func rush(to pose: Pose, timeout: TimeInterval = 15) async -> Outcome {
        camera.moveAbsolute(to: pose, speed: 24)
        let started = Date()
        var last: Pose?
        var still = 0
        while !Task.isCancelled, Date().timeIntervalSince(started) < timeout {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let p = await camera.readPose() else { continue }
            if MotionMath.isOnTarget(p, pose) { return .arrived }
            still = (p == last) ? still + 1 : 0
            last = p
            if still >= 6 {
                camera.moveAbsolute(to: pose, speed: 24)
                still = 0
            }
        }
        return Task.isCancelled ? .cancelled : .stoppedShort(last ?? pose)
    }

    /// Off-air repositioning time: quick, but still eased. 0.6 to 2 seconds depending on distance.
    static func repositionTime(_ a: Pose, _ b: Pose) -> Double {
        let d = max(Double(abs(a.pan - b.pan)) / 3000, Double(abs(a.tilt - b.tilt)) / 1800, Double(abs(a.zoom - b.zoom)) / 12000)
        return min(max(0.6 + d, 0.6), 2.0)
    }

    /// A position read that tolerates a dropped UDP reply.
    func readPose(attempts: Int = 3) async -> Pose? {
        for _ in 0..<attempts {
            if let p = await camera.readPose() { return p }
            if Task.isCancelled { return nil }
        }
        return nil
    }

    /// The steady glide (0.13).
    ///
    /// Earlier versions shaped every axis along an easing curve and kept correcting it. Pan and tilt have 255
    /// fine speeds but the zoom only 15 coarse ones, so the zoom ran its own way and the two never lined up:
    /// the shot turned, then zoomed, then the pan hurried to catch up, and the finish was a string of small
    /// per-axis fixes. This one is deliberately plain:
    ///
    /// 1. The zoom (the coarse axis) picks the one steady speed that comes closest to the move's time, and its
    ///    run time becomes the move's length.
    /// 2. Pan and tilt each get the one steady speed that covers their distance in that same time, so all
    ///    three start together and arrive together. The camera's own ramp (about 0.7 s) softens the start and
    ///    the stop; there is no easing curve on top.
    /// 3. While moving, pan and tilt are gently re-timed (at most twice a second, by at most a quarter) to
    ///    keep pace with where the zoom really is. The zoom itself never changes speed.
    /// 4. Each axis stops when what's left is about what it covers while it slows down.
    /// 5. After the move, the recorded readings refine the SpeedMap.
    ///
    /// `easing` is kept for older saved moves but no longer shapes the motion.
    /// `to.zoom` is the zoom READING to drive to; `zoomTarget` is the zoom direct that then finishes it (they
    /// differ on the X1 Ultra, see `perform`). `focus` is sent just ahead of that zoom direct.
    func glide(from: Pose, to: Pose, duration: Double, easing _: Easing, progress: @Sendable (Double) -> Void,
               zoomDone: @Sendable () -> Void = {}, zoomTarget: Int? = nil, focus: Int? = nil) async {
        let c = calibration
        let lensTarget = zoomTarget ?? to.zoom
        let lag = max(c.latency, camera.latencyEstimate * 0.75 + 0.03)
        let hold = min(max(c.holdTime, 0.04), 0.5)
        let map = speedMap
        var learner = CalibrationLearner(start: from)
        let axes = SpeedMap.Axis.allCases
        let journey = axes.map { MoveTrace.coord(to, $0) - MoveTrace.coord(from, $0) }
        let minJourney: [Double] = [6, 6, 120]
        var active = axes.indices.map { abs(journey[$0]) >= minJourney[$0] }
        // What an axis still covers after it is told to stop, beyond the lag already counted in flight (the
        // motion test measured about 0.3 s of travel after a stop, network included; tuned in 0.11.5).
        let coast = max(0, 0.3 - lag)

        // 1. The zoom's steady step and the move's real length.
        var zoomStep = 0
        var length = max(duration, 0.5)
        if active[2] {
            func runTime(_ s: Int) -> Double {
                var total = 0.0
                for q in 0..<64 {
                    let z = Double(from.zoom) + journey[2] * (Double(q) + 0.5) / 64
                    total += abs(journey[2]) / 64 / max(abs(map.speed(.zoom, step: Double(s), zoom: z)), 1)
                }
                return total
            }
            // The slowest step that still finishes within the move's time (the fastest if none does).
            var n = 15
            for s in 1...15 where runTime(s) <= length { n = s; break }
            length = max(runTime(n), 0.5)
            zoomStep = journey[2] > 0 ? n : -n
        }
        /// Seconds the zoom (at its steady step, by the map) takes from position a to b.
        func zoomTime(from a: Double, to b: Double) -> Double {
            guard zoomStep != 0, (b - a) * Double(zoomStep) > 0 else { return 0 }
            var total = 0.0
            for q in 0..<32 {
                let z = a + (b - a) * (Double(q) + 0.5) / 32
                total += abs(b - a) / 32 / max(abs(map.speed(.zoom, step: Double(zoomStep), zoom: z)), 1)
            }
            return total
        }
        var trace = MoveTrace(from: from, to: to, duration: length, easing: .linear, lag: lag)
        trace.lead = 0

        /// Where the zoom is planned to be at time t (pan and tilt need it if the camera slows them zoomed in).
        func plannedZoom(_ t: Double) -> Double {
            Double(from.zoom) + (active[2] ? journey[2] * min(max(t / length, 0), 1) : 0)
        }
        // 2. Pan and tilt: the speed that covers each journey in the same time.
        var wanted = [0.0, 0.0]
        for i in 0..<2 where active[i] { wanted[i] = journey[i] / length }

        let started = Date()
        let readings = Locked<[MoveTrace.Sample]>([])
        let reader = Task { [camera] in
            while !Task.isCancelled {
                let asked = Date()
                if let p = await camera.readPose() {
                    let rtt = Date().timeIntervalSince(asked)
                    readings.value.append(MoveTrace.Sample(t: asked.addingTimeInterval(rtt / 2).timeIntervalSince(started), pose: p))
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        defer { reader.cancel() }

        // Slowest step per axis. A tiny journey (less than the usual slowest step covers in about a second)
        // uses step 1 instead: on 12-09 a 15-unit pan at step 4 ran 24 units and had to come back.
        let minStep = (0..<2).map { i -> Int in
            abs(journey[i]) < abs(map.speed(axes[i], step: Double(c.minPanTiltStep), zoom: Double(from.zoom))) * 1.2 ? 1 : c.minPanTiltStep
        }
        var steppers = (0..<2).map { SteadyStepper(limit: 255, minMoving: minStep[$0]) }
        var pace = wanted
        var lastPace = 0.0
        var zoomRatio: Double? = nil
        var steps = [0, 0, 0]
        var lastSent: [Int]? = nil

        /// Distance the map says the commands since time x have covered on axis i, up to now (still in flight).
        func inFlight(_ i: Int, since x: Double, now: Double, zoom: Double) -> Double {
            var total = 0.0
            for (n, cmd) in trace.commands.enumerated() {
                let start = max(cmd.t, x)
                let end = min(n + 1 < trace.commands.count ? trace.commands[n + 1].t : now, now)
                if end > start { total += map.speed(axes[i], step: Double(MoveTrace.step(cmd, axes[i])), zoom: zoom) * (end - start) }
            }
            return total
        }

        let firstZoomAt = 0.0
        let zoomOut = journey[2] < 0
        let leadIn = map.zoomStopLead ?? SpeedMap.defaultZoomStopLead
        let zoomStopLead = min(max(zoomOut ? (map.zoomStopLeadOut ?? max(leadIn, SpeedMap.defaultZoomStopLeadOut)) : leadIn, 0), 0.6)
        var zoomStopSpeed: Double? = nil
        /// The zoom's real speed (units/s, unsigned) from the last ~0.6 s of readings, once it's past its ramp.
        /// The map can be well off for the zoom (its speed changes a lot across the range), so this is what
        /// stops it and what pan and tilt keep pace with.
        func measuredZoomSpeed(at r: MoveTrace.Sample) -> Double? {
            guard zoomStep != 0, r.t >= firstZoomAt + lag + 0.8 else { return nil }
            let recent = readings.value.filter { $0.t >= r.t - 0.6 }
            guard let a = recent.first, a.t <= r.t - 0.3 else { return nil }
            let v = Double(r.pose.zoom - a.pose.zoom) / (r.t - a.t)
            return (v > 0) == (zoomStep > 0) && abs(v) > 50 ? abs(v) : nil
        }

        var zoomReported = false
        var zoomFinished = false
        var zoomStoppedAt: Double? = nil
        var zoomRest: MoveTrace.Sample? = nil
        var k = 0
        while !Task.isCancelled {
            let t = Double(k) * hold
            progress(min(t / length, 1) * 0.97)
            let r = readings.value.last
            let zNow = r.map { Double($0.pose.zoom) } ?? plannedZoom(t)

            // Each axis: stop once what's left (after what's already in flight) is about its coasting distance.
            if let r {
                let tau = r.t - lag
                for i in 0..<3 where active[i] && steps[i] != 0 {
                    let done = MoveTrace.coord(r.pose, axes[i]) - MoveTrace.coord(from, axes[i])
                    var left = journey[i] - done - inFlight(i, since: tau, now: t, zoom: zNow)
                    var v = abs(map.speed(axes[i], step: Double(steps[i]), zoom: zNow))
                    // Zoom: when its real speed is known, trust it over the map (on 12-09 a fast zoom-out ran
                    // 900 units past the end because the map had it at half speed).
                    var ahead = coast + hold / 2
                    if i == 2, let real = measuredZoomSpeed(at: r) {
                        // The zoom stops almost at once when told (unlike pan and tilt), so count only what it
                        // has done since its latest reading, plus the learned stop lead.
                        left = journey[2] - done - (journey[2] > 0 ? 1 : -1) * real * max(t - r.t, 0)
                        v = real
                        ahead = zoomStopLead + hold / 2
                        zoomStopSpeed = real
                    }
                    if (left > 0) != (journey[i] > 0) || abs(left) <= v * ahead { active[i] = false }
                }
            }
            // No readings at all: stop on the clock.
            if r == nil, t >= length { active = [false, false, false] }
            // 0.15.8: once the zoom has stopped and coasted to rest (its readings are real then), a miss that
            // would put the saved focus off is finished with the camera's own zoom direct, and the saved focus
            // goes right after. Before, the zoom was corrected by a separate landing about a second after the whole
            // shot had stopped: a stop, a pause, then a snap. (A zoom direct sent as the stop instead of the coast
            // was tried: the lens lurched over the last ~300 units.)
            if !active[2], zoomStoppedAt == nil { zoomStoppedAt = t }
            // 0.15.10: the finish waits until the zoom READS still. A fast zoom-out goes on for up to half a second
            // after its stop, and what the camera adds to the focus during the zoom direct depends on exactly
            // where the lens starts from (a reading taken 0.3 s after the stop was up to 150 units early).
            if !zoomReported, let at = zoomStoppedAt, t - at >= Self.zoomCoastTime, let r,
               Self.zoomAtRest(readings.value, since: at) || t - at >= Self.zoomRestTimeout {
                zoomReported = true
                zoomRest = r
                zoomFinished = finishZoom(at: r.pose.zoom, on: lensTarget, focus: focus)
                zoomDone()
            }
            if !active.contains(true) { break }
            // Safety: never run much past the plan.
            if t > length + 3 { break }

            // 3. Pan and tilt keep a STEADY pace that ends with the zoom (0.15.5). The zoom's speed changes a lot
            //    across the range, so the time it still needs comes from its speed profile (the map with the
            //    measured tele cap), scaled by how fast it really runs. Pan and tilt are re-paced from that at most
            //    every 0.6 s and only when it is more than 10% off: 0.15.4 followed the zoom's share of POSITION
            //    every tick, which front-loaded tilt and braked it nine times in 2.5 s.
            if zoomStep != 0, let r {
                if active[2] {
                    if t - lastPace >= 0.6, t >= lag + 0.9, let real = measuredZoomSpeed(at: r) {
                        let dz: Double = journey[2] > 0 ? 1 : -1
                        let zSeen = Double(r.pose.zoom)
                        // The measurement spans the last ~0.6 s, so compare it with the map ~0.3 s back.
                        let mapThen = max(abs(map.speed(.zoom, step: Double(zoomStep), zoom: zSeen - dz * real * 0.3)), 1)
                        let ratio = min(max(real / mapThen, 0.6), 1.6)
                        zoomRatio = zoomRatio.map { 0.5 * $0 + 0.5 * ratio } ?? ratio
                        let zNowEst = zSeen + dz * real * max(t - r.t, 0)
                        // Pan and tilt end a little after the zoom (0.15.8), so the zoom's exact finish and the focus
                        // that follows it happen while the shot is still moving.
                        let remaining = max(zoomTime(from: zNowEst, to: Double(to.zoom)) / (zoomRatio ?? 1), 0.3) + Self.panTiltTail
                        let tau = r.t - lag
                        for i in 0..<2 where active[i] && journey[i] != 0 {
                            let done = MoveTrace.coord(r.pose, axes[i]) - MoveTrace.coord(from, axes[i])
                                + inFlight(i, since: tau, now: t, zoom: zNow)
                            var v = (journey[i] - done) / remaining
                            let lo = abs(wanted[i]) * 0.6, hi = abs(wanted[i]) * 1.6
                            v = journey[i] > 0 ? min(max(v, lo), hi) : max(min(v, -lo), -hi)
                            // Re-pace when more than 10% off. 0.15.6 waited until the finish would be 0.35 s apart
                            // from the zoom's: on the camera axes then fell ~45 behind and caught up in a burst
                            // (1 Smooth of 14, against 5 of 14 with this rule).
                            if abs(v - pace[i]) > abs(pace[i]) * 0.1 { pace[i] = v }
                        }
                        lastPace = t
                    }
                } else if t - lastPace >= 0.6 {
                    // The zoom has finished. Keep the pace pan and tilt already have: 0.15.7 brought the rest in
                    // over half a second at up to twice the speed, which showed as a burst after the zoom stopped.
                    // Only an axis that would still need more than a second at its pace speeds up, by at most a
                    // quarter, and an axis that would arrive within the coast slows down (it stops on the rule).
                    let tau = r.t - lag
                    for i in 0..<2 where active[i] && journey[i] != 0 && pace[i] != 0 {
                        let done = MoveTrace.coord(r.pose, axes[i]) - MoveTrace.coord(from, axes[i])
                            + inFlight(i, since: tau, now: t, zoom: zNow)
                        let left = (journey[i] - done) / pace[i] // seconds at the current pace
                        if left > 1.0 { pace[i] *= min(left, 1.25) }
                    }
                    lastPace = t
                }
            }

            for i in 0..<2 {
                guard active[i] else { steps[i] = 0; continue }
                let s = steppers[i].next(map.step(axes[i], for: pace[i], zoom: plannedZoom(t)), now: t)
                // A tiny journey still moves at the slowest steady step.
                steps[i] = s != 0 ? s : (journey[i] > 0 ? minStep[i] : -minStep[i])
            }
            steps[2] = active[2] ? zoomStep : 0
            if steps != lastSent {
                let cmd = MoveTrace.Command(t: Date().timeIntervalSince(started), pan: steps[0], tilt: steps[1], zoom: steps[2])
                camera.drive(panSpeed: cmd.pan, tiltSpeed: cmd.tilt, zoomSpeed: cmd.zoom)
                trace.commands.append(cmd)
                lastSent = steps
            }
            learner.commanded(MotionMath.Command(panStep: steps[0], tiltStep: steps[1], zoomStep: steps[2]), dt: hold)
            k += 1
            await Self.sleep(until: started.addingTimeInterval(Double(k) * hold))
        }
        // A zoom finished by zoom direct is left to complete (a zoom stop would cut it short).
        if zoomFinished && !Task.isCancelled { camera.drive(panSpeed: 0, tiltSpeed: 0, zoomSpeed: 0) } else { camera.stopAll() }
        // Pan and tilt finished before the zoom had come to rest: finish it now.
        if !zoomReported, !Task.isCancelled {
            let at = zoomStoppedAt ?? Date().timeIntervalSince(started)
            await Self.sleep(until: started.addingTimeInterval(at + Self.zoomCoastTime))
            while !Task.isCancelled, !Self.zoomAtRest(readings.value, since: at),
                  Date().timeIntervalSince(started) - at < Self.zoomRestTimeout {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if let p = await readPose() {
                zoomRest = MoveTrace.Sample(t: Date().timeIntervalSince(started), pose: p)
                zoomFinished = finishZoom(at: p.zoom, on: lensTarget, focus: focus)
            }
            zoomReported = true
            zoomDone()
        }
        trace.commands.append(MoveTrace.Command(t: Date().timeIntervalSince(started), pan: 0, tilt: 0, zoom: 0))
        // Let it come to rest (the camera's own stop ramp) so the trace shows where it really ended.
        if !Task.isCancelled {
            let stopAt = Date()
            var last: Pose?
            while Date().timeIntervalSince(stopAt) < 1 {
                try? await Task.sleep(nanoseconds: 120_000_000)
                let p = readings.value.last?.pose
                if let p, p == last { break }
                last = p
            }
        }
        reader.cancel()
        trace.samples = readings.value
        lastTrace = trace
        onTrace?(trace)
        guard !Task.isCancelled else { return }
        var refined = speedMap
        trace.learn(into: &refined)
        // Where did the zoom really stop compared with the target? Move the stop lead halfway toward what
        // would have hit it (only for a zoom stopped by the rule at a measured speed).
        // Only when a reading came in well after the stop (a missing final reading taught it a wrong lead).
        // (0.15.8: from the reading where the zoom came to rest, before any zoom direct finished it.)
        let zoomStopT = trace.commands.first(where: { $0.zoom == 0 && $0.t > 0 }).map(\.t) ?? trace.commands.last?.t
        if zoomStep != 0, let v = zoomStopSpeed, v > 300, let last = zoomRest ?? trace.samples.last,
           let stopT = zoomStopT, last.t >= stopT + 0.2 {
            let end = last.pose
            let over = Double(end.zoom - to.zoom) * (journey[2] > 0 ? 1 : -1)
            if abs(over) < 3000 {
                let ideal = min(max(zoomStopLead + over / v, 0), 0.6)
                let lead = zoomStopLead + 0.5 * (ideal - zoomStopLead)
                if zoomOut { refined.zoomStopLeadOut = lead } else { refined.zoomStopLead = lead }
            }
        }
        if refined != speedMap {
            speedMap = refined
            onSpeedMapLearned?(refined)
        }
        if let end = trace.samples.last?.pose {
            learner.observe(end)
            let learned = learner.updated(calibration)
            if learned != calibration {
                calibration = learned
                onCalibrationLearned?(learned)
            }
        }
    }

    /// The least time the zoom takes to come to rest after a stop (measured: about 0.3 s, network included).
    static let zoomCoastTime = 0.3
    /// The zoom is taken to be at rest by now even if its readings haven't said so.
    static let zoomRestTimeout = 1.5

    /// Whether the zoom has read the same for about a third of a second, in readings taken after its stop at
    /// time `since`. (The X1 Ultra's zoom readings come in coarse steps, about 147 units at the wide end, so two
    /// equal readings in a row can still be a lens that is creeping.)
    static func zoomAtRest(_ samples: [MoveTrace.Sample], since: Double) -> Bool {
        let after = samples.filter { $0.t >= since + 0.1 }
        guard let last = after.last else { return false }
        var first = last
        for s in after.reversed() {
            guard abs(s.pose.zoom - last.pose.zoom) <= 2 else { break }
            first = s
        }
        return last.t - first.t >= 0.28
    }
    /// Pan and tilt are paced to end this long after the zoom, so the zoom's exact finish (and the focus after
    /// it) happen while the shot is still moving.
    static let panTiltTail = 0.5
    /// Pan/tilt units an axis may end past the end point without being brought back.
    static let overshootAllowance = 24

    /// Finishes the zoom with the camera's zoom direct, so the lens ends in exactly the same place every time
    /// the shot is recalled (the X1 Ultra moves the focus with the zoom, about 0.25 focus units per zoom unit at
    /// wide and 0.53 at tele, and a sharp picture allows about ±10). Returns whether it sent one: nothing is sent
    /// when the lens already rests on this target's zoom direct.
    ///
    /// The saved `focus` goes first, less what the camera will add to it while the zoom direct runs. In that
    /// order the camera takes both and the focus ends on the saved position within a few units (measured 12-31,
    /// 12 landings on two shots). The other order needs a tele/wide zoom drive pair before the camera accepts a
    /// focus position at all, which blurs the picture for almost a second after the shot has landed.
    @discardableResult
    func finishZoom(at zoom: Int, on target: Int, focus: Int? = nil) -> Bool {
        guard camera.zoomHeldAt != target else { return false }
        if let focus {
            let carry = FocusCarryMath.carry(focusCarry[target] ?? [], target: target, from: zoom)
            let first = (focus - Int(carry.rounded())) & 0xFFFF
            let sent = camera.pullFocus(first)
            if sent { focusPull = (target, zoom, first, Date()) }
            VISCAClient.note("finish: zoom reads \(zoom), direct \(target); focus \(focus) less carry \(Int(carry.rounded())) = \(first)\(sent ? "" : " (not sent: zoom direct in the way)")")
        }
        camera.zoomTo(target)
        zoomDirectedTo = target
        return true
    }

    /// After `perform`: waits for the focus pull to finish, reads the lens and returns its focus position. What
    /// the camera added to the focus on the way in is remembered for this shot's next landing. If the lens is
    /// not on the saved position (the first landing on a shot after an update, a lost command, a One Push or a
    /// camera preset recalled in between), the landing is done once more from where the lens is now: the zoom
    /// is released, and the focus and the shot's zoom direct (`zoom`) are sent again with what was just learned.
    /// That one shows (a moment of blur). Without `zoom` the focus position is simply forced.
    public func settleFocus(on saved: Int, zoom: Int? = nil) async -> Int? {
        let pull = focusPull
        focusPull = nil
        // The pull takes about a second for 120 units and the zoom direct runs alongside it. Reading the focus
        // sends a focus stop, which would end a pull that is still running.
        let since = pull.map { Date().timeIntervalSince($0.at) } ?? 0
        let wait = max(1.7 - since, camera.zoomBusy + 0.5)
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        guard !Task.isCancelled, var reading = await steadyFocus() else { return nil }
        VISCAClient.note("focus landed on \(reading), saved \(saved)\(pull.map { " (sent \($0.sent) from zoom \($0.zoom))" } ?? "")")
        if let pull { learnCarry(pull, landed: reading) }
        for _ in 0..<2 {
            if abs(FocusCarryMath.wrap(reading - saved)) <= Self.focusTolerance { break }
            var again: (target: Int, zoom: Int, sent: Int, at: Date)?
            if let zoom {
                // Forcing the focus where the lens is after the release would leave it wrong again as soon as
                // the zoom goes back onto the shot (near tele the release moves the zoom about 30 units).
                await camera.releaseZoomHold()
                guard !Task.isCancelled, let here = await stillPose() else { break }
                finishZoom(at: here.zoom, on: zoom, focus: saved)
                again = focusPull
                focusPull = nil
            }
            if again == nil { camera.setFocus(saved) }
            try? await Task.sleep(nanoseconds: UInt64((camera.zoomBusy + 1.7) * 1_000_000_000))
            guard !Task.isCancelled, let now = await steadyFocus() else { break }
            reading = now
            VISCAClient.note("focus put right: landed on \(reading), saved \(saved)\(again.map { " (sent \($0.sent) from zoom \($0.zoom))" } ?? "")")
            if let again { learnCarry(again, landed: reading) }
        }
        return reading
    }

    /// The camera's position once its zoom has read the same three times running.
    func stillPose() async -> Pose? {
        var last: Pose?
        var same = 0
        for _ in 0..<12 {
            guard let p = await readPose() else { return last }
            same = p.zoom == last?.zoom ? same + 1 : 0
            last = p
            if same >= 2 { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return last
    }

    /// The lens's focus position once two readings in a row agree (a stray reply can't pass for one).
    func steadyFocus() async -> Int? {
        var last: Int?
        for _ in 0..<6 {
            guard let v = await camera.readFocus() else { continue }
            if let last, abs(FocusCarryMath.wrap(v - last)) <= 2 { return v }
            last = v
        }
        return nil
    }

    func learnCarry(_ pull: (target: Int, zoom: Int, sent: Int, at: Date), landed: Int) {
        let carry = FocusCarryMath.wrap(landed - pull.sent)
        var points = focusCarry[pull.target] ?? []
        // A zoom direct from further away than a glide ever stops, or a focus that ended nowhere near the line
        // (a lost command), says nothing about the lens.
        guard abs(pull.zoom - pull.target) <= 1500, abs(carry) <= 900 else { return }
        if points.count >= 3, abs(Double(carry) - FocusCarryMath.carry(points, target: pull.target, from: pull.zoom)) > 60 { return }
        points.append(FocusCarry(zoom: pull.zoom, carry: carry))
        focusCarry[pull.target] = Array(points.suffix(FocusCarryMath.kept))
        onFocusCarryLearned?(focusCarry)
    }

    /// Finishes on `target`. Usually the glide already ended within the tolerance and nothing happens.
    /// Otherwise one combined move (the camera's own absolute move, all axes together) finishes it: the old
    /// per-axis roll-in showed as a string of separate little corrections, one axis after another.
    func settle(on target: Pose, from: Pose? = nil) async -> Outcome {
        let c = calibration
        // A zoom direct that finishes the glide's zoom is still running: its readings are only an estimate.
        let busy = camera.zoomBusy
        if busy > 0 { try? await Task.sleep(nanoseconds: UInt64(busy * 1_000_000_000)) }
        guard var now = await readPose() else {
            camera.moveAbsolute(to: target, speed: c.landingSpeed)
            return .sentWithoutFeedback
        }
        // Right after a zoom direct the camera reports its target; the zoom is where it was sent.
        // After a zoom direct the zoom is where the camera puts that target, which can read 100-200 off it
        // (9269 reads 9122 on the X1 Ultra) but is the same every time: leave it.
        if busy > 0 || zoomDirectedTo == target.zoom || camera.zoomHeldAt == target.zoom || abs(now.zoom - target.zoom) <= 8 {
            now.zoom = target.zoom
        }
        VISCAClient.note("settle: at \(now.pan),\(now.tilt),\(now.zoom) target \(target.pan),\(target.tilt),\(target.zoom) busy \(busy)")
        if MotionMath.isOnTarget(now, target, tolerance: c.settleTolerance) { return .arrived }
        // 0.15.8: the camera's absolute pan/tilt move ignores its speed byte on the X1 Ultra (700 units in about
        // 0.35 s at speed 1 or 12, measured 12-13), so the landing was a visible snap. A small miss now creeps in
        // at the slowest drive steps instead, and the zoom (already finished by zoom direct) is left alone.
        let ptMiss = max(abs(now.pan - target.pan), abs(now.tilt - target.tilt))
        if ptMiss <= 60, abs(now.zoom - target.zoom) <= 64 {
            // Long enough for the gap at the slowest steps (a camera whose slow steps are slower than the X1 Ultra's).
            return await creep(to: target, from: from, timeout: max(4, Double(ptMiss) / 5))
        }
        return await land(on: target)
    }

    /// Closes a small pan/tilt gap with the slowest drive steps (about 15 units/s), stopping each axis when it is
    /// within what it coasts. Reads like the end of the move rather than a separate correction.
    /// An axis that went a little PAST the end point (up to `overshootAllowance`) is left there: going back is the
    /// one correction that always shows, and a few units of framing don't.
    func creep(to target: Pose, from: Pose? = nil, timeout: Double = 4) async -> Outcome {
        let c = calibration
        func overshot(_ error: Int, _ journey: Int) -> Bool {
            journey != 0 && error != 0 && (error > 0) != (journey > 0) && abs(error) <= Self.overshootAllowance
        }
        let journey = from.map { (pan: target.pan - $0.pan, tilt: target.tilt - $0.tilt) } ?? (pan: 0, tilt: 0)
        let started = Date()
        var last: Pose?
        var steps = (pan: 0, tilt: 0)
        while !Task.isCancelled, Date().timeIntervalSince(started) < timeout {
            guard let p = await camera.readPose() else { continue }
            last = p
            func step(_ error: Int, _ current: Int) -> Int {
                // Keep going until within the coast (about 4 units at step 1); never start for a gap that small.
                let a = abs(error)
                if a <= 3 || (current == 0 && a <= c.settleTolerance) { return 0 }
                let s = a > 30 ? 3 : (a > 14 ? 2 : 1)
                return error > 0 ? s : -s
            }
            let ep = target.pan - p.pan, et = target.tilt - p.tilt
            let next = (pan: overshot(ep, journey.pan) ? 0 : step(ep, steps.pan),
                        tilt: overshot(et, journey.tilt) ? 0 : step(et, steps.tilt))
            if next.pan == 0 && next.tilt == 0 { break }
            if next != steps {
                steps = next
                camera.drive(panSpeed: steps.pan, tiltSpeed: steps.tilt, zoomSpeed: 0)
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        camera.drive(panSpeed: 0, tiltSpeed: 0, zoomSpeed: 0)
        if Task.isCancelled { camera.stopAll(); return .cancelled }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let end = await readPose() ?? last ?? target
        let close = (abs(end.pan - target.pan) <= c.settleTolerance || overshot(target.pan - end.pan, journey.pan))
            && (abs(end.tilt - target.tilt) <= c.settleTolerance || overshot(target.tilt - end.tilt, journey.tilt))
        return close ? .arrived : .stoppedShort(end)
    }

    /// Finishes exactly on `target` with the camera's own absolute move at a slow speed. Usually the glide has
    /// already got within a few units, so this is a tiny, invisible correction. Waits until the camera arrives
    /// or stops moving.
    func land(on target: Pose) async -> Outcome {
        let c = calibration
        guard var last = await readPose() else {
            camera.moveAbsolute(to: target, speed: c.landingSpeed)
            return .sentWithoutFeedback
        }
        if MotionMath.isOnTarget(last, target, tolerance: c.settleTolerance) { camera.stopAll(); return .arrived } // close enough: no visible nudge
        // Tiny errors finish gently; a bigger miss finishes briskly instead of creeping for seconds.
        let miss = max(abs(last.pan - target.pan), abs(last.tilt - target.tilt), abs(last.zoom - target.zoom) / 8)
        camera.moveAbsolute(to: target, speed: min(c.landingSpeed + miss / 10, 24))
        var still = 0
        let deadline = Date().addingTimeInterval(c.landingTimeout)
        while !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let p = await camera.readPose() else { continue }
            if MotionMath.isOnTarget(p, target) { return .arrived }
            still = (p == last) ? still + 1 : 0
            last = p
            if still >= 5 { // not moving for half a second: ask once more, firmly
                if MotionMath.isOnTarget(p, target, tolerance: c.settleTolerance) { return .arrived }
                camera.moveAbsolute(to: target, speed: c.blindSpeed)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if let q = await readPose(), MotionMath.isOnTarget(q, target, tolerance: c.settleTolerance) { return .arrived }
                return .stoppedShort(await readPose() ?? last)
            }
        }
        if Task.isCancelled { camera.stopAll(); return .cancelled }
        return .stoppedShort(last)
    }

    /// Sleeps to an absolute deadline so a slow position reply doesn't stretch the whole move.
    static func sleep(until deadline: Date) async {
        let wait = deadline.timeIntervalSinceNow
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
    }
}

/// Learns how far the camera really moves per speed step, from what a move commanded vs. what it measured.
/// The starting numbers are guesses; after a couple of moves the glide lands close and the final correction
/// is tiny.
public struct CalibrationLearner: Sendable {
    private let start: Pose
    private var latest: Pose
    private var panStepSeconds = 0.0
    private var tiltStepSeconds = 0.0
    private var zoomStepSeconds = 0.0

    public init(start: Pose) {
        self.start = start
        latest = start
    }

    public mutating func observe(_ pose: Pose) { latest = pose }

    public mutating func commanded(_ cmd: MotionMath.Command, dt: Double) {
        panStepSeconds += Double(cmd.panStep) * dt
        tiltStepSeconds += Double(cmd.tiltStep) * dt
        zoomStepSeconds += Double(cmd.zoomStep) * dt
    }

    /// The rates measured so far in this move (units per second per speed step), or nil while too little has
    /// moved to tell. Used during a glide so an axis that runs faster or slower than calibrated is corrected
    /// within a fraction of a second, which keeps all axes at the same percentage.
    public func liveRates() -> (pan: Double?, tilt: Double?, zoom: Double?) {
        func rate(_ moved: Int, _ stepSeconds: Double, _ minStepSeconds: Double, _ minMoved: Int) -> Double? {
            guard abs(stepSeconds) >= minStepSeconds, abs(moved) >= minMoved,
                  (Double(moved) > 0) == (stepSeconds > 0) else { return nil }
            return Double(moved) / stepSeconds
        }
        return (rate(latest.pan - start.pan, panStepSeconds, 6, 30),
                rate(latest.tilt - start.tilt, tiltStepSeconds, 6, 30),
                rate(latest.zoom - start.zoom, zoomStepSeconds, 1.5, 300))
    }

    /// Blends each measured rate halfway into the calibration, ignoring tiny moves and wild readings.
    public func updated(_ c: MotionCalibration) -> MotionCalibration {
        var out = c
        func blend(_ old: Double, moved: Int, stepSeconds: Double, minStepSeconds: Double) -> Double {
            guard abs(stepSeconds) >= minStepSeconds, moved != 0, (Double(moved) > 0) == (stepSeconds > 0) else { return old }
            let measured = Double(moved) / stepSeconds
            let clamped = min(max(measured, old / 4), old * 4)
            return (old + clamped) / 2
        }
        out.panUnitsPerSecondPerStep = blend(c.panUnitsPerSecondPerStep, moved: latest.pan - start.pan,
                                             stepSeconds: panStepSeconds, minStepSeconds: 20)
        out.tiltUnitsPerSecondPerStep = blend(c.tiltUnitsPerSecondPerStep, moved: latest.tilt - start.tilt,
                                              stepSeconds: tiltStepSeconds, minStepSeconds: 20)
        out.zoomUnitsPerSecondPerStep = blend(c.zoomUnitsPerSecondPerStep, moved: latest.zoom - start.zoom,
                                              stepSeconds: zoomStepSeconds, minStepSeconds: 4)
        return out
    }
}
