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
    /// Command rate in Hz.
    public var tickRate: Double = 20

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

    public enum Outcome: Equatable, Sendable {
        case arrived
        case cancelled
        /// Couldn't read the camera's position; the camera was sent straight to the end point instead.
        case sentWithoutFeedback
        /// The camera stopped moving short of the end point.
        case stoppedShort(Pose)
    }

    public init(camera: PTZCamera, calibration: MotionCalibration = MotionCalibration(), speedMap: SpeedMap? = nil) {
        self.camera = camera
        self.calibration = calibration
        self.speedMap = speedMap ?? SpeedMap(calibration: calibration)
    }

    /// Runs a whole move. Most moves are just "go to the end point"; a start point (A) is optional.
    @discardableResult
    public func perform(_ move: Move, progress: @escaping @Sendable (Double) -> Void = { _ in }) async -> Outcome {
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
        if !MotionMath.isClose(current, move.end, calibration: calibration) {
            await glide(from: current, to: move.end, duration: move.duration, easing: move.easing, progress: progress)
        }
        if Task.isCancelled { camera.stopAll(); return .cancelled }
        let outcome = await land(on: move.end)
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

    /// The self-healing glide.
    ///
    /// 1. Plan: the framing travels in a straight line from A to B (see FramePath): pan, tilt and the width of
    ///    the shot share one progress value that follows the easing curve, so everything in the picture slides
    ///    straight from where it starts to where it ends.
    /// 2. Feed-forward: the planned speed is turned into a speed step through the learned SpeedMap, so the
    ///    camera is asked for what really produces that speed on this head (not a linear guess).
    /// 3. Watch: position readings arrive on their own beat. Whenever an axis was held at one step between two
    ///    readings, its real speed at that step is measured and the SpeedMap is corrected, during the move.
    /// 4. Pace: the whole shot speeds up or slows down together to stay on time, and an axis that drifts from
    ///    the others is trimmed back to them, with those scales changing slowly. An axis only ever moves toward
    ///    B and stops when it gets there: nothing reverses or goes past B and comes back.
    /// 5. Finish: whatever is left glides in on a steady deceleration, every axis timed to arrive together.
    func glide(from: Pose, to: Pose, duration: Double, easing: Easing, progress: @Sendable (Double) -> Void) async {
        var c = calibration
        c.latency = max(c.latency, camera.latencyEstimate * 0.75 + 0.03)
        let interval = 1.0 / max(c.tickRate, 1)
        var shaper = AxisShaper(calibration: c)
        var learner = CalibrationLearner(start: from)
        var map = speedMap
        let started = Date()
        var tick = 0

        let latest = Locked<(pose: Pose, at: Date)?>(nil)
        let reader = Task { [camera] in
            while !Task.isCancelled {
                let asked = Date()
                if let p = await camera.readPose() {
                    let rtt = Date().timeIntervalSince(asked)
                    latest.value = (p, asked.addingTimeInterval(rtt / 2))
                }
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }
        defer { reader.cancel() }

        let axes = SpeedMap.Axis.allCases
        func coord(_ p: Pose, _ a: SpeedMap.Axis) -> Double {
            switch a { case .pan: return Double(p.pan); case .tilt: return Double(p.tilt); case .zoom: return Double(p.zoom) }
        }
        func stepOf(_ cmd: MotionMath.Command, _ a: SpeedMap.Axis) -> Int {
            switch a { case .pan: return cmd.panStep; case .tilt: return cmd.tiltStep; case .zoom: return cmd.zoomStep }
        }
        let journey = axes.map { coord(to, $0) - coord(from, $0) }
        // Planned in terms of the picture: the framing travels in a straight line from A to B.
        let path = FramePath(from: from, to: to)
        func plannedPoint(_ t: Double) -> [Double] {
            let q = path.point(time: easing.value(min(max(t, 0), 1)))
            return [q.pan, q.tilt, q.zoom]
        }
        /// Planned speed of each axis (units per second) at time progress `t`.
        func plannedVelocity(_ t: Double) -> [Double] {
            guard duration > 0 else { return [0, 0, 0] }
            let h = 0.004, a = max(t - h, 0), b = min(t + h, 1)
            guard b > a else { return [0, 0, 0] }
            let pa = plannedPoint(a), pb = plannedPoint(b)
            return (0..<3).map { (pb[$0] - pa[$0]) / ((b - a) * duration) }
        }
        /// Only ever move an axis toward B: a speed the other way is dropped to zero.
        func towardB(_ v: Double, _ i: Int) -> Double {
            if journey[i] == 0 { return 0 }
            return (v > 0) == (journey[i] > 0) ? v : 0
        }
        // An axis that has reached B stops there; it never goes past and comes back.
        var arrived = [false, false, false]
        // Speed commands actually sent, with when they took effect (motor lag included).
        var history: [(at: Date, cmd: MotionMath.Command)] = []
        var previous: (pose: Pose, at: Date)?
        var lastUsed: Date?
        var pace = [1.0, 1.0, 1.0]
        var paceTarget = [1.0, 1.0, 1.0]
        var lastCmd = MotionMath.Command(panStep: 0, tiltStep: 0, zoomStep: 0)

        func send(_ v: MotionMath.Velocity) {
            let cmd = shaper.shape(v, dt: interval)
            camera.drive(panSpeed: cmd.panStep, tiltSpeed: cmd.tiltStep, zoomSpeed: cmd.zoomStep)
            learner.commanded(cmd, dt: interval)
            lastCmd = cmd
            history.append((at: Date().addingTimeInterval(c.latency), cmd: cmd))
            if history.count > 200 { history.removeFirst(history.count - 200) }
        }

        /// What an axis was commanded over [a, b]: its time-weighted mean step and the distance the map
        /// predicted for that. Nil if the axis stopped, reversed or swung too much to say which step it measured.
        func window(_ axis: SpeedMap.Axis, from a: Date, to b: Date) -> (step: Double, predicted: Double)? {
            guard let before = history.last(where: { $0.at <= a }) else { return nil }
            var segments = [(at: a, step: stepOf(before.cmd, axis))]
            for h in history where h.at > a && h.at <= b { segments.append((at: h.at, step: stepOf(h.cmd, axis))) }
            let total = b.timeIntervalSince(a)
            guard total > 0 else { return nil }
            var weighted = 0.0, predicted = 0.0
            for (i, seg) in segments.enumerated() {
                let end = i + 1 < segments.count ? segments[i + 1].at : b
                let d = end.timeIntervalSince(seg.at)
                let s = Double(seg.step)
                weighted += s * d
                predicted += (s > 0 ? 1 : s < 0 ? -1 : 0) * map.speed(axis, step: s) * d
            }
            let steps = segments.map { $0.step }
            guard let lo = steps.min(), let hi = steps.max(), lo * hi > 0 else { return nil }
            let mean = weighted / total
            guard abs(mean) >= 1, Double(hi - lo) <= max(2, 0.25 * abs(mean)), predicted != 0 else { return nil }
            return (mean, predicted)
        }

        while !Task.isCancelled {
            let elapsed = Date().timeIntervalSince(started)
            let p = duration > 0 ? min(elapsed / duration, 1) : 1
            progress(p * 0.97)

            // Watch: learn from each new reading.
            if let reading = latest.value, reading.at != lastUsed {
                lastUsed = reading.at
                learner.observe(reading.pose)
                // Measure over at least 0.15 s so a unit or two of reading noise doesn't count as speed.
                if let prev = previous {
                    let dt = reading.at.timeIntervalSince(prev.at)
                    if dt >= 0.15 {
                        for a in axes {
                            guard let w = window(a, from: prev.at, to: reading.at) else { continue }
                            let moved = coord(reading.pose, a) - coord(prev.pose, a)
                            let enough = a == .zoom ? 40.0 : 6.0
                            guard abs(moved) >= enough, (moved > 0) == (w.step > 0) else { continue }
                            // The camera covered moved/predicted of what the map expected; learn that ratio at the mean step.
                            let step = Int(abs(w.step).rounded())
                            let measured = map.speed(a, step: Double(step)) * moved / w.predicted
                            // Learn fast while the map is new, then settle down so one odd reading can't upset it.
                            let weight = map.samples[a.rawValue] < 10 ? 0.5 : 0.15
                            map.learn(a, step: step, measured: measured, weight: weight)
                        }
                        previous = reading
                    }
                } else {
                    previous = reading
                }
                // Pace: all axes share one progress along the path. The whole shot speeds up or slows down
                // together to stay on time, and an axis that has drifted from the others is trimmed back to
                // them, so the framing stays on the straight line from A to B instead of each axis
                // chasing its own schedule.
                let along = path.progress(of: reading.pose)
                for i in 0..<3 where !arrived[i] {
                    if let a = along[i], a >= 1 { arrived[i] = true }
                }
                if p < 1 {
                    let then = max(reading.at.timeIntervalSince(started) - c.latency, 0)
                    let planned = path.u(easing.value(duration > 0 ? min(then / duration, 1) : 1))
                    let known = along.compactMap { $0 }
                    if !known.isEmpty {
                        let together = known.reduce(0, +) / Double(known.count)
                        let overall = min(max(1 + 4 * (planned - together), 0.5), 1.6) // + means behind the plan
                        for i in 0..<3 {
                            var trim = 1.0
                            if let mine = along[i] { trim = min(max(1 + 3 * (together - mine), 0.6), 1.4) }
                            paceTarget[i] = min(max(overall * trim, 0.3), 2)
                        }
                    }
                }
            }

            // Where the camera is now: the last reading moved on by the speed it was running at since then
            // (plus motor lag), so stopping decisions aren't made on a stale position.
            var predicted: Pose?
            if let reading = latest.value {
                let age = min(max(Date().timeIntervalSince(reading.at), 0), 0.5) + c.latency
                func ahead(_ a: SpeedMap.Axis) -> Int {
                    Int((coord(reading.pose, a) + map.speed(a, step: Double(stepOf(lastCmd, a))) * age).rounded())
                }
                predicted = Pose(pan: ahead(.pan), tilt: ahead(.tilt), zoom: ahead(.zoom))
            }

            if p >= 1 {
                // Finish: steady deceleration onto the end point, from a lag-compensated position estimate.
                guard let predicted else { break }
                if MotionMath.isOnTarget(predicted, to, tolerance: c.settleTolerance) || elapsed > duration + 3 { break }
                let approach = MotionMath.approachSpeeds(from: predicted, to: to, calibration: c, map: map)
                // Only toward B, and every axis timed to arrive at the same moment, so the last stretch is
                // still a straight line (an axis finishing early is what makes a shot "hook" at the end).
                let left = [Double(to.pan - predicted.pan), Double(to.tilt - predicted.tilt), Double(to.zoom - predicted.zoom)]
                var speeds = [towardB(approach.pan, 0), towardB(approach.tilt, 1), towardB(approach.zoom, 2)]
                for i in 0..<3 where arrived[i] { speeds[i] = 0 }
                let finishTime = (0..<3).map { speeds[$0] != 0 ? abs(left[$0] / speeds[$0]) : 0 }.max() ?? 0
                if finishTime > 0 {
                    for i in 0..<3 where speeds[i] != 0 { speeds[i] = left[i] / finishTime }
                }
                send(MotionMath.Velocity(pan: map.step(.pan, for: speeds[0]), tilt: map.step(.tilt, for: speeds[1]),
                                         zoom: map.step(.zoom, for: speeds[2])))
            } else {
                // Pace changes gradually (at most 1.5 per second, 3% per tick), so adjustments never show as a bump.
                for i in 0..<3 {
                    let d = paceTarget[i] - pace[i], cap = 1.5 * interval
                    pace[i] += min(max(d, -cap), cap)
                }
                let v = plannedVelocity(p)
                var speeds = (0..<3).map { arrived[$0] ? 0 : towardB(v[$0] * pace[$0], $0) }
                // Never faster than the axis can still stop from before B: an axis may be slowed here, but it
                // can't arrive with speed left and coast past B (which the landing would then pull back).
                if let predicted {
                    let brake = MotionMath.approachSpeeds(from: predicted, to: to, calibration: c, map: map)
                    let limits = [brake.pan, brake.tilt, brake.zoom]
                    for i in 0..<3 where abs(journey[i]) >= (i == 2 ? 200 : 24) {
                        let cap = abs(towardB(limits[i], i))
                        if abs(speeds[i]) > cap { speeds[i] = speeds[i] > 0 ? cap : -cap }
                    }
                }
                send(MotionMath.Velocity(pan: map.step(.pan, for: speeds[0]),
                                         tilt: map.step(.tilt, for: speeds[1]),
                                         zoom: map.step(.zoom, for: speeds[2])))
            }
            tick += 1
            await Self.sleep(until: started.addingTimeInterval(Double(tick) * interval))
        }
        reader.cancel()
        // Ease the speed down rather than cutting it.
        while !Task.isCancelled, !shaper.isAtRest {
            let cmd = shaper.shape(MotionMath.Velocity(pan: 0, tilt: 0, zoom: 0), dt: interval)
            camera.drive(panSpeed: cmd.panStep, tiltSpeed: cmd.tiltStep, zoomSpeed: cmd.zoomStep)
            learner.commanded(cmd, dt: interval)
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
        camera.stopAll()
        if map != speedMap {
            speedMap = map
            onSpeedMapLearned?(map)
        }
        if !Task.isCancelled, let end = await readPose() {
            learner.observe(end)
            let learned = learner.updated(calibration)
            if learned != calibration {
                calibration = learned
                onCalibrationLearned?(learned)
            }
        }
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
