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
        let outcome = await settle(on: move.end)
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

    /// The steady glide (0.11).
    ///
    /// Earlier versions streamed a new speed 20 times a second and kept correcting it from position readings.
    /// Every correction is itself a speed change, and with the camera's own lag those corrections chased each
    /// other, so the shot surged and stalled. This one works the other way round:
    ///
    /// 1. Plan: each axis follows the easing curve. Every `holdTime` (0.1 s) the average speed the plan needs
    ///    for that slice is turned into a step through the SpeedMap (measured by the motion test, refined by
    ///    every move).
    /// 2. Few, calm commands: a step only changes when the plan really needs a different one, never flips back
    ///    and forth, and is never dithered.
    /// 3. Self-healing, gently: about twice a second through the middle of the move, it works out how fast the
    ///    camera has really been going compared with what the map promised, and rescales the rest of the
    ///    journey so it still ends on the point. The rescale itself changes slowly.
    /// 4. After the move, the recorded readings refine the SpeedMap, so the next move needs less rescaling.
    func glide(from: Pose, to: Pose, duration: Double, easing: Easing, progress: @Sendable (Double) -> Void) async {
        let c = calibration
        let lag = max(c.latency, camera.latencyEstimate * 0.75 + 0.03)
        let hold = min(max(c.holdTime, 0.04), 0.5)
        let map = speedMap
        var learner = CalibrationLearner(start: from)
        var trace = MoveTrace(from: from, to: to, duration: duration, easing: easing, lag: lag)
        // The camera follows a speed command late: the network, then its own ramp (the motion test measured
        // 0.6-0.7 s to reach a new speed). Without allowing for that, the camera ran a third of a second behind
        // the plan the whole move, the mid-move check read that as "too slow" and sped it up, and it then hit
        // the end at full speed, overshot and had to come back. So every command is sent `lead` seconds early:
        // the camera's position then follows the plan itself, and the commands finish early enough for the
        // camera's own slow-down to land on the end point.
        let lead = min(lag, duration * 0.25)
        trace.lead = lead
        let started = Date()
        let readings = Locked<[MoveTrace.Sample]>([])
        let reader = Task { [camera] in
            while !Task.isCancelled {
                let asked = Date()
                if let p = await camera.readPose() {
                    let rtt = Date().timeIntervalSince(asked)
                    readings.value.append(MoveTrace.Sample(t: asked.addingTimeInterval(rtt / 2).timeIntervalSince(started), pose: p))
                }
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
        }
        defer { reader.cancel() }

        let axes = SpeedMap.Axis.allCases
        let journey = axes.map { trace.journey($0) }
        let minJourney: [Double] = [24, 24, 200]
        var steppers = [SteadyStepper(limit: 255, minMoving: c.minPanTiltStep), SteadyStepper(limit: 255, minMoving: c.minPanTiltStep)]
        var scale = [1.0, 1.0, 1.0]
        var scaleTarget = [1.0, 1.0, 1.0]
        var lastCheck = -1.0

        // Zoom has only 15 speeds, each 5–30% apart, and even the slowest is brisk, so easing through them shows
        // as surges. Instead the zoom runs at ONE steady step, centred in the move so it keeps pace with pan and
        // tilt, and the camera's own ramp (most of a second) softens its start and stop. It is stopped from the
        // position readings. Its step is only ever changed to a SLOWER one (see below).
        let zoomJourney = journey[2]
        var zoomStep = 0
        var zoomRatio = 1.0
        var zoomPickedAt = 0.0
        var zoomStart = 0.0, zoomEnd = 0.0
        var zoomFinished = abs(zoomJourney) < minJourney[2]
        if !zoomFinished, duration > 0 {
            // Run time that keeps pace with the curve through its middle half: a straight-line move gets the
            // whole duration, an S-curve (which does most of its travel in the middle) a shorter, centred run.
            let middle = easing.value(0.75) - easing.value(0.25)
            let target = min(duration, duration * 0.5 / max(middle, 0.3))
            // The zoom's top speed drops toward telephoto, so a step's run time is the journey taken slice by
            // slice at the speed that step really gets at each slice's zoom position.
            func runTime(_ s: Int) -> Double {
                var total = 0.0
                for q in 0..<64 {
                    let z = Double(from.zoom) + zoomJourney * (Double(q) + 0.5) / 64
                    total += abs(zoomJourney) / 64 / max(abs(map.speed(.zoom, step: Double(s), zoom: z)), 1)
                }
                return total
            }
            // If even the fastest step can't keep pace through the middle half (a long zoom into telephoto),
            // spread the zoom over the whole move instead, at a calmer step, rather than surge mid-range.
            let goal = runTime(15) <= target ? target : max(duration, runTime(15) * 1.05)
            var n = 15
            for s in 1...15 where runTime(s) <= goal { n = s; break }
            let run = runTime(n)
            zoomStart = max((duration - run) / 2, 0)
            zoomEnd = zoomStart + run
            zoomStep = zoomJourney > 0 ? n : -n
            zoomPickedAt = zoomStart
        }
        /// Where the zoom is planned to be at time t (pan and tilt need it: the camera slows them when zoomed in).
        func plannedZoom(_ t: Double) -> Double {
            guard zoomEnd > zoomStart else { return Double(abs(zoomJourney) < minJourney[2] ? from.zoom : to.zoom) }
            return Double(from.zoom) + zoomJourney * min(max((t - zoomStart) / (zoomEnd - zoomStart), 0), 1)
        }

        /// Distance the map says the commands sent so far cover on axis `a` between times x and y.
        /// `atZoom`: the lens position to use for the speed (the latest reading's), instead of the plan's.
        func commanded(_ a: SpeedMap.Axis, from x: Double, to y: Double, atZoom: Double? = nil) -> Double {
            guard y > x else { return 0 }
            var total = 0.0
            for (n, cmd) in trace.commands.enumerated() {
                let start = max(cmd.t, x)
                let end = min(n + 1 < trace.commands.count ? trace.commands[n + 1].t : y, y)
                if end > start {
                    total += map.speed(a, step: Double(MoveTrace.step(cmd, a)), zoom: atZoom ?? plannedZoom((start + end) / 2 + lead)) * (end - start)
                }
            }
            return total
        }

        var k = 0
        while !Task.isCancelled {
            let t0 = Double(k) * hold
            // pt0..pt1: the part of the plan this command is for (sent `lead` early).
            let pt0 = t0 + lead
            // Past the end of the plan only a zoom that is still on its way keeps going (a long zoom into
            // telephoto can take longer than the move): stopping it and finishing later shows as a pause and a
            // second zoom.
            if pt0 >= duration {
                let zoomRunning = zoomStep != 0 && !zoomFinished && pt0 < max(zoomEnd, duration) + 2
                guard zoomRunning, !readings.value.isEmpty else { break }
            }
            let pt1 = min(pt0 + hold, duration)
            let pNow = duration > 0 ? min(pt0 / duration, 1) : 1
            progress(pNow * 0.97)

            // Mid-move check. Not until the camera has had time to get up to speed (its ramp is about twice the
            // lag), and only gently: the speed map is measured now, so a big correction is more likely a late
            // or sparse reading (a VPN gives one every quarter second) than a real error.
            if let r = readings.value.last, pNow >= 0.25, pNow < 0.75, t0 >= 2 * lag + 0.2, t0 - lastCheck >= 0.45 {
                lastCheck = t0
                let tau = r.t - lag // the commands this reading reflects were sent up to here
                for (i, a) in axes.enumerated() where a != .zoom && abs(journey[i]) >= minJourney[i] {
                    let done = MoveTrace.coord(r.pose, a) - MoveTrace.coord(from, a)
                    let promised = commanded(a, from: 0, to: tau)
                    guard abs(promised) >= abs(journey[i]) * 0.05, (promised > 0) == (done > 0) || done == 0 else { continue }
                    // How the camera really compares with the map, on this axis, in this move.
                    // Within 10% counts as right: the reading's timing isn't exact enough to tell smaller errors.
                    var m = min(max(done / promised, 0.7), 1.4)
                    if abs(m - 1) < 0.15 { m = 1 }
                    let inFlight = m * commanded(a, from: tau, to: t0)
                    let leftNeeded = journey[i] - done - inFlight
                    let leftPlanned = journey[i] * (1 - easing.value(pNow))
                    guard abs(leftPlanned) > abs(journey[i]) * 0.05 else { continue }
                    // Position error left over after allowing for the camera's real speed, within 5% left alone.
                    var r = leftNeeded / leftPlanned
                    if abs(r - 1) < 0.05 { r = 1 }
                    let wanted = min(max(min(max(r, 0.8), 1.25) / m, 0.75), 1.33)
                    if abs(wanted - scaleTarget[i]) > 0.03 { scaleTarget[i] = wanted }
                }
            }
            // Zoom faster than the map: the zoom takes about a second to reach full speed, so a speed measured
            // mid-zoom can look too SLOW just because it's still ramping (0.11.3 trusted that, picked a faster
            // step and under-counted how far it would still travel, so the zoom ran far past the end point and
            // came back). It can't look too FAST that way, so only that is acted on: allow for the extra travel
            // and, if it would finish well early, drop to a slower step.
            if zoomStep != 0, !zoomFinished, pt0 - zoomPickedAt >= 0.5, pt0 < zoomStart + 0.6 * (zoomEnd - zoomStart),
               let r = readings.value.last {
                let recent = readings.value.filter { $0.t >= max(zoomPickedAt - lead + lag, t0 - 0.9) }
                if let first = recent.first, let last = recent.last, last.t - first.t >= 0.2 {
                    let real = Double(last.pose.zoom - first.pose.zoom) / (last.t - first.t)
                    let zNow = Double(r.pose.zoom)
                    let mapped = map.speed(.zoom, step: Double(zoomStep), zoom: Double(first.pose.zoom + last.pose.zoom) / 2)
                    if (real > 0) == (mapped > 0), abs(real) > abs(mapped) * 1.12 {
                        zoomRatio = min(abs(real / mapped), 1.5)
                        let tau = r.t - lag
                        let left = zoomJourney - Double(r.pose.zoom - from.zoom) - zoomRatio * commanded(.zoom, from: tau, to: t0, atZoom: zNow)
                        let timeLeft = zoomEnd - pt0
                        if timeLeft > 0.6, (left > 0) == (zoomJourney > 0), abs(left / timeLeft) < abs(real) * 0.85 {
                            let s = Int(map.step(.zoom, for: abs(left / timeLeft) / zoomRatio, zoom: zNow).rounded())
                            // A few steps at a time: a big drop shows as the zoom suddenly crawling.
                            let picked = min(max(s, 1, abs(zoomStep) - 4), abs(zoomStep)) * (zoomJourney > 0 ? 1 : -1)
                            if picked != zoomStep { zoomStep = picked; zoomPickedAt = pt0 }
                        }
                    }
                }
            }
            // Zoom: stop when what's left is about what the camera covers while it slows to a stop. The stop is
            // from the position readings, so a map that's a little off just finishes the zoom a little early or
            // late, in the right place.
            if zoomStep != 0, !zoomFinished, pt0 >= zoomStart, let r = readings.value.last {
                let tau = r.t - lag
                // Speeds at the lens's current position: near telephoto the zoom runs at a fraction of its
                // mid-range speed, and counting the mid-range speed stopped it far too early (0.11.5).
                let zNow = Double(r.pose.zoom)
                let v = abs(map.speed(.zoom, step: Double(zoomStep), zoom: zNow)) * zoomRatio
                let left = zoomJourney - Double(r.pose.zoom - from.zoom) - zoomRatio * commanded(.zoom, from: tau, to: t0, atZoom: zNow)
                // `left` already allows for the lag; the motion test measured the zoom coasting about 0.3 s of travel
                // after a stop, so only the part of that beyond the lag is added.
                if (left > 0) != (zoomJourney > 0) || abs(left) <= v * (hold / 2 + max(0, 0.3 - lag)) { zoomFinished = true }
            }
            if zoomStep != 0, !zoomFinished, readings.value.isEmpty, pt0 >= zoomEnd { zoomFinished = true }
            var steps = [0, 0, 0]
            steps[2] = zoomFinished || pt0 < zoomStart ? 0 : zoomStep
            for i in 0..<2 {
                // The rescale eases in at no more than 0.5 per second, so it never shows as a bump.
                let cap = 0.5 * hold
                scale[i] += min(max(scaleTarget[i] - scale[i], -cap), cap)
                let a = axes[i]
                let slice = pt1 - pt0
                let speed = slice > 0 && duration > 0
                    ? journey[i] * (easing.value(pt1 / duration) - easing.value(pt0 / duration)) / slice * scale[i] : 0
                steps[i] = steppers[i].next(map.step(a, for: speed, zoom: plannedZoom((pt0 + pt1) / 2)), now: t0)
            }
            let cmd = MoveTrace.Command(t: Date().timeIntervalSince(started), pan: steps[0], tilt: steps[1], zoom: steps[2])
            camera.drive(panSpeed: cmd.pan, tiltSpeed: cmd.tilt, zoomSpeed: cmd.zoom)
            trace.commands.append(cmd)
            learner.commanded(MotionMath.Command(panStep: cmd.pan, tiltStep: cmd.tilt, zoomStep: cmd.zoom), dt: hold)
            k += 1
            await Self.sleep(until: started.addingTimeInterval(Double(k) * hold))
        }
        camera.stopAll()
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

    /// Finishes on `target`. Usually the glide already ended within the tolerance and nothing happens. A small
    /// miss rolls in at one slow, steady speed per axis (one gentle movement, no lurch); only a big miss, or a
    /// camera that won't report its position, uses the camera's own absolute move.
    func settle(on target: Pose) async -> Outcome {
        let c = calibration
        guard let now = await readPose() else {
            camera.moveAbsolute(to: target, speed: c.landingSpeed)
            return .sentWithoutFeedback
        }
        if MotionMath.isOnTarget(now, target, tolerance: c.settleTolerance) { return .arrived }
        let miss = max(abs(now.pan - target.pan), abs(now.tilt - target.tilt), abs(now.zoom - target.zoom) / 8)
        guard miss <= 400 else { return await land(on: target) }
        let axes = SpeedMap.Axis.allCases
        let lag = max(c.latency, camera.latencyEstimate * 0.75 + 0.03) + 0.04
        let tolerance = axes.map { Double(c.settleTolerance) * ($0 == .zoom ? 8 : 1) }
        var steps = axes.enumerated().map { pair -> Int in
            let (i, a) = pair
            let e = MoveTrace.coord(target, a) - MoveTrace.coord(now, a)
            guard abs(e) > tolerance[i] else { return 0 }
            // Take about 0.8 s, but never faster than a slow pan (150 units/s) or zoom (1500).
            let speed = min(abs(e) / 0.8, a == .zoom ? 1500 : 150)
            let step = max(Int(speedMap.step(a, for: speed, zoom: Double(now.zoom)).rounded()), 1)
            return e > 0 ? step : -step
        }
        camera.drive(panSpeed: steps[0], tiltSpeed: steps[1], zoomSpeed: steps[2])
        let deadline = Date().addingTimeInterval(3)
        while !Task.isCancelled, Date() < deadline, steps.contains(where: { $0 != 0 }) {
            try? await Task.sleep(nanoseconds: 40_000_000)
            guard let p = await camera.readPose() else { continue }
            var changed = false
            for (i, a) in axes.enumerated() where steps[i] != 0 {
                let e = MoveTrace.coord(target, a) - MoveTrace.coord(p, a)
                // Stop early by the distance it will still cover during the lag.
                let ahead = abs(speedMap.speed(a, step: Double(steps[i]), zoom: Double(p.zoom))) * lag
                if abs(e) <= ahead + tolerance[i] / 2 || (e > 0) != (steps[i] > 0) { steps[i] = 0; changed = true }
            }
            if changed { camera.drive(panSpeed: steps[0], tiltSpeed: steps[1], zoomSpeed: steps[2]) }
        }
        camera.stopAll()
        if Task.isCancelled { return .cancelled }
        try? await Task.sleep(nanoseconds: 200_000_000)
        if let p = await readPose(), MotionMath.isOnTarget(p, target, tolerance: c.settleTolerance) { return .arrived }
        return await land(on: target)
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
