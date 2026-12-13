import XCTest
import CoreGraphics
@testable import PTZFlowCore

final class EasingTests: XCTestCase {
    func testEndpoints() {
        for e in Easing.allCases {
            XCTAssertEqual(e.value(0), 0, accuracy: 1e-9, e.label)
            XCTAssertEqual(e.value(1), 1, accuracy: 1e-9, e.label)
            XCTAssertEqual(e.value(0.5), 0.5, accuracy: 1e-9, e.label)
        }
    }

    func testSmoothCurvesStartAndEndAtRest() {
        for e in [Easing.easeInOut, .gentle, .drift] {
            XCTAssertLessThan(abs(e.slope(0)), 0.05, e.label)
            XCTAssertLessThan(abs(e.slope(1)), 0.05, e.label)
        }
    }

    func testMonotonic() {
        for e in Easing.allCases {
            var last = -1.0
            for i in 0...100 {
                let v = e.value(Double(i) / 100)
                XCTAssertGreaterThanOrEqual(v, last - 1e-12)
                last = v
            }
        }
    }
}

final class VISCATests: XCTestCase {
    func testHeader() {
        let p = VISCA.packet(.command, payload: [0x81, 0x01, 0x06, 0x04, 0xFF], sequence: 0x0102_0304)
        XCTAssertEqual(p, [0x01, 0x00, 0x00, 0x05, 0x01, 0x02, 0x03, 0x04, 0x81, 0x01, 0x06, 0x04, 0xFF])
    }

    func testExtendedDriveSplitsSpeedIntoNibbles() {
        let cmd = VISCA.panTiltDriveExtended(panSpeed: 0xA7, tiltSpeed: 0x05, pan: .right, tilt: .stop)
        XCTAssertEqual(cmd, [0x81, 0x01, 0x06, 0x11, 0x0A, 0x07, 0x00, 0x05, 0x02, 0x03, 0xFF])
    }

    func testExtendedDriveClampsSpeed() {
        let cmd = VISCA.panTiltDriveExtended(panSpeed: 999, tiltSpeed: -4, pan: .left, tilt: .up)
        XCTAssertEqual(Array(cmd[4...7]), [0x0F, 0x0F, 0x00, 0x00])
    }

    func testZoomExtended() {
        XCTAssertEqual(VISCA.zoomVariableExtended(speed: 5), [0x81, 0x01, 0x04, 0x07, 0x0A, 0x02, 0x05, 0xFF])
        XCTAssertEqual(VISCA.zoomVariableExtended(speed: -20), [0x81, 0x01, 0x04, 0x07, 0x0A, 0x03, 0x0F, 0xFF])
        XCTAssertEqual(VISCA.zoomVariableExtended(speed: 0), [0x81, 0x01, 0x04, 0x07, 0x0A, 0x00, 0x00, 0xFF])
    }

    func testParsePanTiltSigned() {
        // pan = -2 (0xFFFE), tilt = 0x0123
        let reply: [UInt8] = [0x90, 0x50, 0x0F, 0x0F, 0x0F, 0x0E, 0x00, 0x01, 0x02, 0x03, 0xFF]
        let pt = VISCA.parsePanTilt(reply)
        XCTAssertEqual(pt?.pan, -2)
        XCTAssertEqual(pt?.tilt, 0x0123)
    }

    func testParseZoom() {
        XCTAssertEqual(VISCA.parseZoom([0x90, 0x50, 0x04, 0x00, 0x00, 0x00, 0xFF]), 0x4000)
        XCTAssertNil(VISCA.parseZoom([0x90, 0x41, 0xFF]))
    }

    func testNibblesRoundTrip() {
        for v in [-32768, -1, 0, 1, 0x1234, 32767] {
            XCTAssertEqual(VISCA.signed16(VISCA.nibbles(v)[...]), v)
        }
    }
}

final class MotionMathTests: XCTestCase {
    func testTargetFollowsCurve() {
        let from = Pose(pan: 0, tilt: 0, zoom: 0)
        let to = Pose(pan: 1000, tilt: -200, zoom: 4000)
        let mid = MotionMath.target(from: from, to: to, duration: 4, easing: .gentle, progress: 0.5)
        XCTAssertEqual(mid.pose, Pose(pan: 500, tilt: -100, zoom: 2000))
        XCTAssertGreaterThan(mid.panVelocity, 0)
        XCTAssertLessThan(mid.tiltVelocity, 0)
    }

    func testCorrectionPushesTowardTarget() {
        var c = MotionCalibration()
        c.correctionGain = 1
        let cmd = MotionMath.command(target: Pose(pan: 100, tilt: 0, zoom: 0), panVelocity: 0, tiltVelocity: 0,
                                     zoomVelocity: 0, measured: Pose(pan: 0, tilt: 0, zoom: 0), calibration: c)
        XCTAssertGreaterThan(cmd.panStep, 0)
        XCTAssertEqual(cmd.tiltStep, 0)
    }

    func testStepsAreClamped() {
        let cmd = MotionMath.command(target: .home, panVelocity: 1e9, tiltVelocity: -1e9, zoomVelocity: 1e9,
                                     measured: nil, calibration: MotionCalibration())
        XCTAssertEqual(cmd, MotionMath.Command(panStep: 255, tiltStep: -255, zoomStep: 15))
    }
}

final class UpdateTests: XCTestCase {
    func testVersionCompare() {
        XCTAssertTrue(UpdateChecker.isNewer("v0.2.0", than: "0.1.9"))
        XCTAssertTrue(UpdateChecker.isNewer("1.0", than: "0.9.9"))
        XCTAssertFalse(UpdateChecker.isNewer("v0.1.0", than: "0.1.0"))
        XCTAssertFalse(UpdateChecker.isNewer("0.1.0", than: "0.1.1"))
        XCTAssertFalse(UpdateChecker.isNewer("nightly", than: "0.1.0"))
        XCTAssertTrue(UpdateChecker.isNewer("v1.2.3-beta", than: "1.2.2"))
    }

    func testDecodeRelease() throws {
        let json = #"{"tag_name":"v0.2.0","html_url":"https://github.com/o/r/releases/tag/v0.2.0","name":"0.2.0","body":"notes"}"#
        let r = try JSONDecoder().decode(ReleaseInfo.self, from: Data(json.utf8))
        XCTAssertEqual(r.version, "0.2.0")
        XCTAssertEqual(r.htmlURL.absoluteString, "https://github.com/o/r/releases/tag/v0.2.0")
    }
}

final class ControlServerTests: XCTestCase {
    func testRouteParsing() {
        XCTAssertEqual(ControlServer.route(fromRequest: "GET /scene/Sermon%20Close?x=1 HTTP/1.1\r\nHost: x\r\n\r\n"), ["scene", "Sermon Close"])
        XCTAssertEqual(ControlServer.route(fromRequest: "GET /stop HTTP/1.1\r\n\r\n"), ["stop"])
        XCTAssertNil(ControlServer.route(fromRequest: "DELETE /stop HTTP/1.1\r\n\r\n"))
        XCTAssertNil(ControlServer.route(fromRequest: ""))
    }
}

final class RemoteStateTests: XCTestCase {
    func testJogParsing() {
        XCTAssertEqual(RemoteJog.parse(["jog", "0.5", "-0.25", "0"]), RemoteJog(pan: 0.5, tilt: -0.25, zoom: 0))
        XCTAssertEqual(RemoteJog.parse(["jog", "3", "-9"]), RemoteJog(pan: 1, tilt: -1, zoom: 0))
        XCTAssertEqual(RemoteJog.parse(["jog", "stop"]), RemoteJog(pan: 0, tilt: 0, zoom: 0))
        XCTAssertTrue(RemoteJog.parse(["jog", "stop"])!.isStill)
        XCTAssertNil(RemoteJog.parse(["jog"]))
        XCTAssertNil(RemoteJog.parse(["jog", "fast"]))
        XCTAssertNil(RemoteJog.parse(["jog", "nan", "0", "0"]))
        XCTAssertNil(RemoteJog.parse(["jog", "0", "0", "0", "0"]))
    }

    func testScenesAndPresets() throws {
        let moves = [
            Move(id: "a", name: "Wide", ecammScene: "Walk-in", end: .home, duration: 3, easing: .silk),
            Move(id: "b", name: "Pulpit", ecammScene: "Sermon", end: .home, duration: 3, easing: .silk),
            Move(id: "c", name: "Spare", ecammScene: "", end: .home, duration: 3, easing: .silk),
            Move(id: "d", name: "Band", ecammScene: nil, end: .home, duration: 3, easing: .silk),
            Move(id: "e", name: "Fifth", ecammScene: "sermon", end: .home, duration: 3, easing: .silk),
        ]
        XCTAssertEqual(RemoteState.sceneNames(moves, extra: ["Slides", "WALK-IN", " "]), ["Walk-in", "Sermon", "Slides"])
        let infos = RemoteState.moveInfos(moves) { $0 == "b" }
        XCTAssertEqual(infos.map(\.preset), [1, 2, 3, 4, nil])
        XCTAssertEqual(infos[1].hasThumbnail, true)
        XCTAssertNil(infos[2].scene)

        let state = RemoteState(version: "0.6.0", connected: true, running: nil, progress: 0, lastMove: "b",
                                scene: "Sermon", tracking: false, power: nil, focusMode: "Smooth auto",
                                scenes: ["Sermon"], moves: infos)
        let json = try XCTUnwrap(String(data: ControlResponse.json(state).body, encoding: .utf8))
        XCTAssertTrue(json.contains(#""lastMove":"b""#))
        XCTAssertEqual(try JSONDecoder().decode(RemoteState.self, from: Data(json.utf8)), state)
    }
}

final class SilkTests: XCTestCase {
    func testSilkStartsAndEndsWithNoKick() {
        // Velocity and acceleration are ~0 at both ends.
        XCTAssertLessThan(abs(Easing.silk.slope(0)), 1e-3)
        XCTAssertLessThan(abs(Easing.silk.slope(1)), 1e-3)
        let h = 0.01
        let accelStart = (Easing.silk.slope(h) - Easing.silk.slope(0)) / h
        XCTAssertLessThan(abs(accelStart), 0.05)
    }

    func testSlewLimiterCapsChange() {
        var s = SlewLimiter(maxRatePerSecond: 100)
        XCTAssertEqual(s.step(toward: 255, dt: 0.05), 5, accuracy: 1e-9)
        XCTAssertEqual(s.step(toward: -255, dt: 0.05), 0, accuracy: 1e-9)
    }

    func testDithererAveragesFractionalSpeed() {
        var d = StepDitherer(limit: 255)
        let out = (0..<100).map { _ in d.next(1.3) }
        XCTAssertEqual(Double(out.reduce(0, +)) / 100, 1.3, accuracy: 0.02)
        XCTAssertTrue(out.allSatisfy { $0 == 1 || $0 == 2 })
        XCTAssertEqual(d.next(0), 0)
        XCTAssertEqual(d.next(-0.6), -1)
    }

    func testDithererHoldsSteadyAtCruiseSpeed() {
        var d = StepDitherer(limit: 255)
        let out = (0..<50).map { i in d.next(40.4 + 0.3 * sin(Double(i))) }
        XCTAssertEqual(Set(out).count, 1, "cruise speed should not flicker between steps: \(out)")
    }

    func testShaperNeverJumps() {
        var shaper = AxisShaper(calibration: MotionCalibration())
        var last = 0
        for _ in 0..<40 {
            let cmd = shaper.shape(MotionMath.Velocity(pan: 255, tilt: 0, zoom: 0), dt: 0.05)
            XCTAssertLessThanOrEqual(abs(cmd.panStep - last), 51) // 1000 steps/s * 0.05 s, +1 for rounding
            last = cmd.panStep
        }
        XCTAssertEqual(last, 255)
    }

    func testCorrectionIgnoresTinyErrorsAndIsCapped() {
        let c = MotionCalibration()
        let tiny = MotionMath.velocity(target: Pose(pan: 3, tilt: 0, zoom: 0), panVelocity: 0, tiltVelocity: 0,
                                       zoomVelocity: 0, measured: .home, calibration: c)
        XCTAssertEqual(tiny.pan, 0)
        let huge = MotionMath.velocity(target: Pose(pan: 30000, tilt: 0, zoom: 0), panVelocity: 0, tiltVelocity: 0,
                                       zoomVelocity: 0, measured: .home, calibration: c)
        XCTAssertEqual(huge.pan, c.maxPanTiltCorrection / c.panUnitsPerSecondPerStep, accuracy: 1e-9)
    }

    func testMoveReachesEndPointOnSimulatedCamera() async {
        let cam = SimulatedCamera()
        var c = MotionCalibration()
        c.tickRate = 50
        c.latency = 0
        let engine = MoveEngine(camera: cam, calibration: c)
        let move = Move(id: "t", name: "t", end: Pose(pan: 400, tilt: -150, zoom: 0), duration: 3, easing: .silk)
        let outcome = await engine.perform(move)
        XCTAssertEqual(outcome, .arrived)
        XCTAssertTrue(MotionMath.isOnTarget(cam.pose, move.end, tolerance: c.settleTolerance), "\(cam.pose)") // this close is left alone (no visible nudge)
        // One steady speed per axis (0.13): only a handful of speed commands for the whole move.
        if let trace = engine.lastTrace { XCTAssertLessThanOrEqual(trace.commands.count, 10, "\(trace.commands)") }
    }
}

/// A camera that integrates speed commands using the default calibration.
final class SimulatedCamera: PTZCamera, @unchecked Sendable {
    private let lock = NSLock()
    /// How much faster the real camera moves than the calibration assumes (1 = exactly as calibrated).
    var speedScale = 1.0
    /// Extra factor for zoom alone, like a lens that runs faster than the calibration thinks.
    var zoomScale = 1.0
    /// Every Nth position read is "lost", like a dropped UDP reply.
    var dropEvery = 0
    private var reads = 0
    private var absoluteTarget: Pose?
    /// A zoom direct (zoomTo) in progress: the zoom runs there on its own while pan/tilt keep driving.
    private var zoomTarget: Int?
    private var p = (pan: 0.0, tilt: 0.0, zoom: 0.0)
    private var v = (pan: 0, tilt: 0, zoom: 0)
    /// The zoom's top speed (units/s) at each zoom position (like the BirdDog's lower top speed toward telephoto).
    var zoomCap: ((Double) -> Double)?
    /// The camera's own speed ramp (seconds, a first-order time constant): 0 = it changes speed instantly.
    var ramp = 0.0
    private var av = (pan: 0.0, tilt: 0.0, zoom: 0.0)
    private var lastUpdate = Date()
    private(set) var glideSpeeds: [Int] = []
    let c = MotionCalibration()

    var pose: Pose {
        lock.lock(); defer { lock.unlock() }
        integrate()
        return Pose(pan: Int(p.pan.rounded()), tilt: Int(p.tilt.rounded()), zoom: Int(p.zoom.rounded()))
    }

    static func capped(_ v: Double, _ cap: Double?) -> Double {
        guard let cap else { return v }
        return v < 0 ? -min(-v, cap) : min(v, cap)
    }

    private func integrate() {
        let now = Date()
        let dt = now.timeIntervalSince(lastUpdate)
        lastUpdate = now
        if let t = absoluteTarget {
            let step = 3000 * dt
            func approach(_ x: Double, _ to: Int) -> Double {
                let d = Double(to) - x
                return abs(d) <= step ? Double(to) : x + (d > 0 ? step : -step)
            }
            p = (approach(p.pan, t.pan), approach(p.tilt, t.tilt), approach(p.zoom, t.zoom))
            return
        }
        let want = (Double(v.pan) * c.panUnitsPerSecondPerStep * speedScale,
                    Double(v.tilt) * c.tiltUnitsPerSecondPerStep * speedScale,
                    Self.capped(Double(v.zoom) * c.zoomUnitsPerSecondPerStep * speedScale * zoomScale, zoomCap?(p.zoom)))
        if ramp > 0 {
            // Move in small steps so a long gap between reads still follows the ramp.
            var left = dt
            while left > 0 {
                let h = min(left, 0.005)
                let k = 1 - exp(-h / ramp)
                av.pan += (want.0 - av.pan) * k
                av.tilt += (want.1 - av.tilt) * k
                av.zoom += (want.2 - av.zoom) * k
                p.pan += av.pan * h; p.tilt += av.tilt * h; p.zoom += av.zoom * h
                left -= h
            }
        } else {
            av = (want.0, want.1, want.2)
            p.pan += want.0 * dt
            p.tilt += want.1 * dt
            p.zoom += want.2 * dt
        }
        if let z = zoomTarget {
            let d = Double(z) - p.zoom, step = 3000 * dt
            p.zoom = abs(d) <= step ? Double(z) : p.zoom + (d > 0 ? step : -step)
            av.zoom = 0
        }
        p.tilt = max(p.tilt, tiltMin)
        p.zoom = min(max(p.zoom, zoomMin), zoomMax)
    }

    func readPose() async -> Pose? {
        lock.lock()
        reads += 1
        let drop = dropEvery > 0 && reads % dropEvery == 0
        lock.unlock()
        return drop ? nil : pose
    }

    func moveAbsolute(to pose: Pose, speed: Int) {
        lock.lock(); defer { lock.unlock() }
        integrate()
        v = (0, 0, 0)
        av = (0, 0, 0)
        absoluteTarget = pose
        zoomTarget = nil
    }

    func zoomTo(_ zoom: Int) {
        lock.lock(); defer { lock.unlock() }
        integrate()
        v.zoom = 0
        av.zoom = 0
        zoomTarget = zoom
    }

    func drive(panSpeed: Int, tiltSpeed: Int, zoomSpeed: Int) {
        lock.lock(); defer { lock.unlock() }
        integrate()
        absoluteTarget = nil
        if zoomSpeed != 0 { zoomTarget = nil } // a zoom drive takes over from a zoom direct
        v = (panSpeed, tiltSpeed, zoomSpeed)
        glideSpeeds.append(panSpeed)
    }

    func stopAll() {
        lock.lock(); defer { lock.unlock() }
        integrate()
        v = (0, 0, 0)
        absoluteTarget = nil
        zoomTarget = nil
    }

    func setAutoFocus(_ on: Bool) {}
    func onePushFocus() {}
    private(set) var powerOn = true
    func setPower(_ on: Bool) { powerOn = on }
    func readPower() async -> Bool? { powerOn }
    /// Mechanical limits, like the real camera's end stops.
    var tiltMin = -1_000_000.0
    var zoomMin = 0.0
    var zoomMax = 1_000_000.0
}

final class CoordinationTests: XCTestCase {
    func testAxisAheadIsHeldForTheSlowest() {
        let from = Pose(pan: 0, tilt: 0, zoom: 0), to = Pose(pan: 1000, tilt: 0, zoom: 8000)
        // Zoom is 60% of the way, pan only 20%: zoom must wait near 20%, pan keeps its plan.
        let r = MotionMath.coordinated(from: from, to: to, duration: 4, easing: .linear, progress: 0.5,
                                       measured: [0.2, nil, 0.6], lead: 0.05)
        XCTAssertTrue(r.held)
        XCTAssertEqual(r.pose.pan, 500)
        XCTAssertEqual(r.pose.zoom, 4800) // waits where it is (60%), never backs up
        XCTAssertEqual(r.zoomVelocity, 0)
        XCTAssertGreaterThan(r.panVelocity, 0)
    }

    /// Zoom runs 30% faster than the map thinks (the zoom table is no longer learned from moves, only from the
    /// motion test). Pan keeps pace with the zoom's measured speed, so both stay at about the same share of
    /// their journeys. (0.14.3: the limit was 0.15 while the zoom still stopped ~0.4 s early, which hid how far
    /// a 2 s move's zoom gets ahead before its real speed is known; the re-timing can't start before the
    /// zoom's ramp is over, so a zoom this far off the map gets up to about a fifth ahead.)
    func testPanAndZoomMoveTogether() async {
        let cam = SimulatedCamera()
        cam.zoomScale = 1.3
        var c = MotionCalibration()
        c.tickRate = 50
        let engine = MoveEngine(camera: cam, calibration: c)
        let to = Pose(pan: 800, tilt: 0, zoom: 6000)
        let first = await engine.perform(Move(id: "c", name: "c", end: to, duration: 2, easing: .linear))
        XCTAssertEqual(first, .arrived)
        let back = Pose(pan: 0, tilt: 0, zoom: 0)
        let start = cam.pose
        let sampler = Task { () -> Double in
            var worst = 0.0
            while !Task.isCancelled {
                let q = cam.pose
                let fp = Double(start.pan - q.pan) / Double(start.pan - back.pan)
                let fz = Double(start.zoom - q.zoom) / Double(start.zoom - back.zoom)
                if fp > 0.1, fp < 0.9 { worst = max(worst, abs(fp - fz)) }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return worst
        }
        let outcome = await engine.perform(Move(id: "b", name: "b", end: back, duration: 2, easing: .linear))
        sampler.cancel()
        let worst = await sampler.value
        XCTAssertEqual(outcome, .arrived)
        XCTAssertLessThan(worst, 0.27, "pan and zoom drifted apart by \(worst)")
        XCTAssertLessThan(abs(cam.pose.zoom - back.zoom), 300, "zoom ended at \(cam.pose.zoom)")
    }
}

final class LandingTests: XCTestCase {
    /// The calibration is a guess. Even when the camera is twice as fast as assumed, and some position
    /// replies are lost, a move must end exactly on the end point.
    func testLandsExactlyEvenWhenCalibrationIsWrong() async {
        let cam = SimulatedCamera()
        cam.speedScale = 2
        cam.dropEvery = 5
        var c = MotionCalibration()
        c.tickRate = 50
        let engine = MoveEngine(camera: cam, calibration: c)
        let move = Move(id: "t", name: "t", end: Pose(pan: -600, tilt: 220, zoom: 3000), duration: 1.5, easing: .silk)
        let outcome = await engine.perform(move)
        XCTAssertEqual(outcome, .arrived)
        XCTAssertTrue(MotionMath.isOnTarget(cam.pose, move.end, tolerance: c.settleTolerance), "\(cam.pose)") // this close is left alone (no visible nudge)
        // And it learned that the camera is faster than assumed.
        XCTAssertGreaterThan(engine.calibration.panUnitsPerSecondPerStep, MotionCalibration().panUnitsPerSecondPerStep)
    }

    func testAlreadyThereJustLands() async {
        let cam = SimulatedCamera()
        let engine = MoveEngine(camera: cam)
        let outcome = await engine.moveTo(.home)
        XCTAssertEqual(outcome, .arrived)
        XCTAssertTrue(cam.glideSpeeds.allSatisfy { $0 == 0 })
    }

    func testLearnerIgnoresTinyMoves() {
        var l = CalibrationLearner(start: .home)
        l.commanded(MotionMath.Command(panStep: 1, tiltStep: 0, zoomStep: 0), dt: 0.05)
        l.observe(Pose(pan: 50, tilt: 0, zoom: 0))
        XCTAssertEqual(l.updated(MotionCalibration()), MotionCalibration())
    }
}

final class PowerTests: XCTestCase {
    func testPowerBytes() {
        XCTAssertEqual(VISCA.power(on: true), [0x81, 0x01, 0x04, 0x00, 0x02, 0xFF])
        XCTAssertEqual(VISCA.power(on: false), [0x81, 0x01, 0x04, 0x00, 0x03, 0xFF])
        XCTAssertEqual(VISCA.parsePower([0x90, 0x50, 0x02, 0xFF]), true)
        XCTAssertEqual(VISCA.parsePower([0x90, 0x50, 0x03, 0xFF]), false)
        XCTAssertNil(VISCA.parsePower([0x90, 0x50, 0x00, 0x00, 0xFF]))
    }

    func testParkTiltsFullyDownAndZoomsOut() async {
        let cam = SimulatedCamera()
        cam.tiltMin = -400
        cam.moveAbsolute(to: Pose(pan: 120, tilt: 50, zoom: 1500), speed: 24)
        try? await Task.sleep(nanoseconds: 700_000_000)
        let engine = MoveEngine(camera: cam)
        let end = await engine.park(timeout: 10)
        XCTAssertEqual(end?.tilt, -400)
        XCTAssertEqual(end?.zoom, 0)
        XCTAssertEqual(end?.pan, 120)
    }
}

final class TrackingTests: XCTestCase {
    private func person(x: Double, y: Double = 0.45) -> [Detection] {
        [Detection(box: CGRect(x: x - 0.1, y: y - 0.15, width: 0.2, height: 0.3), confidence: 0.9)]
    }

    func testCenteredSubjectDoesNotMoveCamera() {
        var t = TrackingController()
        t.observe(person(x: 0.52), at: 0)
        let cmd = t.command(at: 0, dt: 0.05, zoom: 0)
        XCTAssertEqual(cmd.panStep, 0)
        XCTAssertEqual(cmd.tiltStep, 0)
    }

    func testSubjectToTheRightPansRightAndRampsUp() {
        var t = TrackingController()
        var speeds: [Int] = []
        for i in 0..<20 {
            let time = Double(i) * 0.05
            t.observe(person(x: 0.8), at: time)
            speeds.append(t.command(at: time, dt: 0.05, zoom: 0).panStep)
        }
        XCTAssertGreaterThan(speeds.last!, 0)
        XCTAssertLessThanOrEqual(speeds.first!, 8, "should ease in, not jump")
        // Ramps up, then holds steady (dithering alternates between neighbouring steps for a fractional speed).
        XCTAssertEqual(Array(speeds.prefix(8)), Array(speeds.prefix(8)).sorted())
        let steady = speeds.suffix(10)
        XCTAssertLessThanOrEqual(steady.max()! - steady.min()!, 1)
    }

    func testLostSubjectEasesToStop() {
        var t = TrackingController()
        for i in 0..<30 {
            t.observe(person(x: 0.9), at: Double(i) * 0.05)
            _ = t.command(at: Double(i) * 0.05, dt: 0.05, zoom: 0)
        }
        var last = Int.max
        var time = 1.5
        for _ in 0..<60 {
            time += 0.05
            let s = t.command(at: time + 5, dt: 0.05, zoom: 0).panStep
            XCTAssertLessThanOrEqual(s, last)
            last = s
        }
        XCTAssertEqual(last, 0)
        XCTAssertTrue(t.isAtRest)
    }

    func testZoomedInMovesSlower() {
        XCTAssertEqual(TrackingController.zoomScale(0), 1, accuracy: 1e-9)
        XCTAssertEqual(TrackingController.zoomScale(0x4000), 0.2, accuracy: 1e-9)
    }

    func testSelectorSticksWithSamePerson() {
        var s = SubjectSelector()
        let pastor = Detection(box: CGRect(x: 0.4, y: 0.3, width: 0.15, height: 0.3), confidence: 0.9)
        _ = s.update([pastor], at: 0)
        // A bigger person walks in on the far left; keep following the pastor, who moved slightly.
        let moved = Detection(box: CGRect(x: 0.43, y: 0.3, width: 0.15, height: 0.3), confidence: 0.9)
        let other = Detection(box: CGRect(x: 0.0, y: 0.1, width: 0.3, height: 0.6), confidence: 0.95)
        let chosen = s.update([other, moved], at: 0.1)
        XCTAssertEqual(chosen, moved.box)
    }

    func testOneEuroSmoothsJitter() {
        var f = OneEuroFilter(minCutoff: 0.3, beta: 0.5)
        var outputs: [Double] = []
        for i in 0..<100 {
            outputs.append(f.filter(0.5 + (i % 2 == 0 ? 0.02 : -0.02), dt: 1.0 / 12))
        }
        let spread = outputs.suffix(20).max()! - outputs.suffix(20).min()!
        XCTAssertLessThan(spread, 0.02)
    }
}

final class NDITests: XCTestCase {
    func testFourCC() {
        XCTAssertEqual(NDILayout.fourCCBGRA, 0x4152_4742)
    }

    func testExtraIPsString() {
        XCTAssertEqual(NDILibrary.extraIPsString(["192.168.1.50", "10.0.0.9:5960, 192.168.1.50", " "]), "192.168.1.50,10.0.0.9")
        XCTAssertEqual(NDILibrary.extraIPsString(["", ""]), "")
    }

    func testMissingLibraryIsNil() {
        XCTAssertNil(NDILibrary.load(paths: ["/nonexistent/libndi.dylib"]))
    }

    func testPicksBirdDogByIP() {
        let sources = [
            NDISource(name: "PROCLAIM-PC (Proclaim)", address: "192.168.1.20:5961"),
            NDISource(name: "BIRDDOG-1A2B3 (CAM)", address: "192.168.1.50:5961"),
        ]
        XCTAssertEqual(NDISource.bestMatch(in: sources, cameraHost: "192.168.1.50")?.name, "BIRDDOG-1A2B3 (CAM)")
        XCTAssertEqual(NDISource.bestMatch(in: sources, cameraHost: "")?.name, "BIRDDOG-1A2B3 (CAM)")
    }
}

final class SpeedAndFocusTests: XCTestCase {
    func testSwiftCurveStartsAndEndsAtRestAndPeaksLowerThanSilk() {
        XCTAssertEqual(Easing.swift.value(0), 0, accuracy: 1e-12)
        XCTAssertEqual(Easing.swift.value(1), 1, accuracy: 1e-12)
        XCTAssertLessThan(abs(Easing.swift.slope(0)), 0.01)
        XCTAssertLessThan(abs(Easing.swift.slope(1)), 0.01)
        let peak = { (e: Easing) in (0...100).map { e.slope(Double($0) / 100) }.max() ?? 0 }
        XCTAssertLessThan(peak(.swift), 1.5)
        XCTAssertGreaterThan(peak(.silk), 2)
        // No long crawl: by 90% of the time it is ~99% of the way there... but still easing in.
        XCTAssertGreaterThan(Easing.swift.value(0.9), 0.98)
    }

    func testDithererNeverPulsesAtTheEndOfAMove() {
        var d = StepDitherer(limit: 255)
        // A speed that tails off from 3 steps to nothing, like the last moments of a glide.
        let out = stride(from: 3.0, through: 0, by: -0.05).map { d.next($0) }
        // Once it has stopped it stays stopped: no 0, 1, 0, 1 start-stop.
        if let firstZero = out.firstIndex(of: 0) {
            XCTAssertTrue(out[firstZero...].allSatisfy { $0 == 0 }, "\(out)")
        }
        XCTAssertTrue(out.allSatisfy { $0 >= 0 })
    }

    func testOldCalibrationKeepsLearnedSpeedsButTakesNewLimits() throws {
        let json = #"{"panUnitsPerSecondPerStep":7.5,"tiltUnitsPerSecondPerStep":5,"zoomUnitsPerSecondPerStep":310,"correctionGain":1,"panTiltDeadband":6,"zoomDeadband":40,"maxPanTiltCorrection":240,"maxZoomCorrection":900,"panTiltAcceleration":420,"zoomAcceleration":24,"latency":0.08,"landingSpeed":4,"blindSpeed":10,"landingTimeout":12,"tickRate":20}"#
        let old = try JSONDecoder().decode(MotionCalibration.self, from: Data(json.utf8))
        XCTAssertEqual(old.profile, 1)
        let up = old.upgraded()
        XCTAssertEqual(up.panUnitsPerSecondPerStep, 7.5)
        XCTAssertEqual(up.zoomUnitsPerSecondPerStep, 310)
        XCTAssertEqual(up.panTiltAcceleration, MotionCalibration().panTiltAcceleration)
        XCTAssertEqual(up.profile, MotionCalibration.currentProfile)
        // A current save is left exactly as it is.
        var tuned = MotionCalibration()
        tuned.panTiltAcceleration = 777
        let again = try JSONDecoder().decode(MotionCalibration.self, from: JSONEncoder().encode(tuned))
        XCTAssertEqual(again.upgraded(), tuned)
    }

    func testFinishSlowsSmoothlyIntoTheEndPoint() {
        let c = MotionCalibration()
        let to = Pose(pan: 1000, tilt: 0, zoom: 8000)
        var last = Double.infinity
        for gap in stride(from: 600, through: 0, by: -20) {
            let v = MotionMath.approach(from: Pose(pan: 1000 - gap, tilt: 0, zoom: 8000 - gap * 8), to: to, calibration: c)
            XCTAssertGreaterThanOrEqual(v.pan, 0)
            XCTAssertLessThanOrEqual(v.pan, last + 1e-9, "speed must only fall as it closes in")
            last = v.pan
        }
        XCTAssertEqual(last, 0) // on the point: stopped
        // Overshot: it comes back, gently.
        let back = MotionMath.approach(from: Pose(pan: 1030, tilt: 0, zoom: 8000), to: to, calibration: c)
        XCTAssertLessThan(back.pan, 0)
        XCTAssertGreaterThan(back.pan, -40)
    }

    func testMoveRemembersCameraPreset() throws {
        let m = Move(id: "s", name: "Sermon", end: .home, duration: 3, easing: .swift, cameraPreset: 3)
        XCTAssertEqual(try JSONDecoder().decode(Move.self, from: JSONEncoder().encode(m)).cameraPreset, 3)
        XCTAssertEqual(VISCA.presetSet(2), [0x81, 0x01, 0x04, 0x3F, 0x01, 0x02, 0xFF])
    }

    func testCameraMoveSplitsSpeedsSoBothAxesArriveTogether() {
        let s = MotionMath.splitSpeeds(from: .home, to: Pose(pan: 1000, tilt: 250, zoom: 0), speed: 16)
        XCTAssertEqual(s.pan, 16)
        XCTAssertEqual(s.tilt, 4)
        let t = MotionMath.splitSpeeds(from: .home, to: Pose(pan: 10, tilt: 900, zoom: 0), speed: 24)
        XCTAssertEqual(t.tilt, 21)
        XCTAssertEqual(t.pan, 1)
    }

    func testCameraStyleMoveArrives() async {
        let cam = SimulatedCamera()
        let engine = MoveEngine(camera: cam)
        let move = Move(id: "n", name: "n", end: Pose(pan: 300, tilt: -100, zoom: 2000), duration: 3, easing: .swift,
                        motion: .camera, cameraSpeed: 12)
        let outcome = await engine.perform(move)
        XCTAssertEqual(outcome, .arrived)
        XCTAssertTrue(cam.glideSpeeds.isEmpty, "the camera's own move sends no speed stream")
        let back = try? JSONDecoder().decode(Move.self, from: JSONEncoder().encode(move))
        XCTAssertEqual(back?.motion, .camera)
        XCTAssertEqual(back?.cameraSpeed, 12)
    }

    func testSpeedMapRoundTripsAndIsMonotonic() {
        var m = SpeedMap()
        for step in [1.0, 2.5, 7, 40, 200, 255] {
            XCTAssertEqual(m.step(.pan, for: m.speed(.pan, step: step)), step, accuracy: 1e-6)
        }
        XCTAssertEqual(m.step(.zoom, for: -m.speed(.zoom, step: 9)), -9, accuracy: 1e-6)
        // Teach it that zoom step 3 is really three times faster than guessed.
        for _ in 0..<40 { m.learn(.zoom, step: 3, measured: 3 * 3 * 250) }
        XCTAssertEqual(m.speed(.zoom, step: 3), 2250, accuracy: 150)
        let zs = m.zoom
        XCTAssertTrue(zip(zs, zs.dropFirst()).allSatisfy { $0 < $1 }, "faster steps must stay faster: \(zs)")
        // So to get that speed it now asks for a lower step.
        XCTAssertLessThan(m.step(.zoom, for: 2250), 3.3)
    }

    func testGlideLearnsWhatTheCameraReallyDoes() async {
        let cam = SimulatedCamera()
        cam.speedScale = 2 // the real head is twice as fast as the starting guess
        var c = MotionCalibration()
        c.tickRate = 50
        c.latency = 0
        let engine = MoveEngine(camera: cam, calibration: c)
        let before = engine.speedMap
        let move = Move(id: "l", name: "l", end: Pose(pan: 1500, tilt: 0, zoom: 0), duration: 3, easing: .linear)
        let outcome = await engine.perform(move)
        XCTAssertEqual(outcome, .arrived)
        XCTAssertGreaterThan(engine.speedMap.samples[SpeedMap.Axis.pan.rawValue], 0)
        // For the cruise speed (500 units/s) it now knows to ask for fewer steps than the guess said.
        XCTAssertLessThan(engine.speedMap.step(.pan, for: 500), before.step(.pan, for: 500) * 0.85)
    }

    func testFocusBytes() {
        XCTAssertEqual(VISCA.focusDirect(0x1234), [0x81, 0x01, 0x04, 0x48, 0x01, 0x02, 0x03, 0x04, 0xFF])
        XCTAssertEqual(VISCA.focusDrive(speed: 2), [0x81, 0x01, 0x04, 0x08, 0x22, 0xFF])
        XCTAssertEqual(VISCA.focusDrive(speed: -3), [0x81, 0x01, 0x04, 0x08, 0x33, 0xFF])
        XCTAssertEqual(VISCA.focusDrive(speed: 0), [0x81, 0x01, 0x04, 0x08, 0x00, 0xFF])
        XCTAssertEqual(VISCA.parseFocus([0x90, 0x50, 0x0A, 0x0B, 0x0C, 0x0D, 0xFF]), 0xABCD)
    }

    func testMoveRemembersFocus() throws {
        let m = Move(id: "s", name: "Sermon", end: .home, duration: 3, easing: .swift, focus: 4321)
        let back = try JSONDecoder().decode(Move.self, from: JSONEncoder().encode(m))
        XCTAssertEqual(back.focus, 4321)
    }
}

final class MoveDecodingTests: XCTestCase {
    func testOldSavedMovesStillLoad() throws {
        let json = #"[{"id":"a","name":"A","end":{"pan":1,"tilt":2,"zoom":3},"duration":4,"easing":"gentle"}]"#
        let moves = try JSONDecoder().decode([Move].self, from: Data(json.utf8))
        XCTAssertEqual(moves.first?.trackAfterArriving, false)
        XCTAssertEqual(moves.first?.easing, .gentle)
        XCTAssertNil(moves.first?.focus)
    }
}

final class SteadyMotionTests: XCTestCase {
    /// A plan that hovers around a step boundary must not flip between the two steps.
    func testStepperDoesNotFlicker() {
        var st = SteadyStepper(limit: 255)
        var changes = 0
        var last = 0
        for n in 0..<100 {
            let wanted = 40.5 + (n % 2 == 0 ? 0.3 : -0.3)
            let out = st.next(wanted, now: Double(n) * 0.1)
            if out != last { changes += 1; last = out }
        }
        XCTAssertLessThanOrEqual(changes, 1)
    }

    /// Speeding up and then straight away slowing down waits a moment instead of wobbling.
    func testStepperWaitsBeforeReversing() {
        var st = SteadyStepper(limit: 255)
        XCTAssertEqual(st.next(10, now: 0), 10)
        XCTAssertEqual(st.next(20, now: 0.1), 20)
        XCTAssertEqual(st.next(12, now: 0.2), 20) // too soon to slow down again
        XCTAssertEqual(st.next(12, now: 0.5), 12)
        XCTAssertEqual(st.next(0, now: 0.55), 0) // stopping is always allowed
    }

    /// With a correct speed map the glide lands without any correction and changes speed only ~10 times a second.
    func testSteadyGlideIsCalmAndAccurate() async {
        let cam = SimulatedCamera()
        var c = MotionCalibration()
        c.latency = 0
        let engine = MoveEngine(camera: cam, calibration: c)
        let move = Move(id: "s", name: "s", end: Pose(pan: 900, tilt: 200, zoom: 4000), duration: 3, easing: .swift)
        let outcome = await engine.perform(move)
        XCTAssertEqual(outcome, .arrived)
        let trace = engine.lastTrace
        XCTAssertNotNil(trace)
        if let trace {
            let a = trace.analysis()
            XCTAssertLessThanOrEqual(a.speedChangesPerSecond, 10.5)
            XCTAssertEqual(a.surges, 0, a.summary)
            XCTAssertFalse(trace.samples.isEmpty)
            XCTAssertTrue(trace.csv.hasPrefix("time_s,kind"))
        }
    }

    func testAnalysisSpotsAStall() {
        var trace = MoveTrace(from: .home, to: Pose(pan: 1000, tilt: 0, zoom: 0), duration: 4, easing: .linear, lag: 0)
        var x = 0.0
        for n in 0...200 {
            let t = Double(n) * 0.02
            // Steady 250 units/s, except a stall from 1.6 s to 2.0 s.
            if n > 0 { x += (t > 1.6 && t < 2.0 ? 20 : 250) * 0.02 }
            trace.samples.append(.init(t: t, pose: Pose(pan: Int(x.rounded()), tilt: 0, zoom: 0)))
        }
        trace.commands = [.init(t: 0, pan: 62, tilt: 0, zoom: 0)]
        let stalled = trace.analysis()
        XCTAssertGreaterThanOrEqual(stalled.surges, 1, stalled.summary)
        XCTAssertFalse(stalled.isSmooth)

        var smooth = trace
        smooth.samples = (0...200).map { n in .init(t: Double(n) * 0.02, pose: Pose(pan: Int((Double(n) * 0.02 * 250).rounded()), tilt: 0, zoom: 0)) }
        XCTAssertTrue(smooth.analysis().isSmooth, smooth.analysis().summary)
    }

    /// A move where the camera went twice as fast as the map said teaches the map.
    func testTraceTeachesTheSpeedMap() {
        var map = SpeedMap()
        let before = map.speed(.pan, step: 50)
        var trace = MoveTrace(from: .home, to: Pose(pan: 2000, tilt: 0, zoom: 0), duration: 2, easing: .linear, lag: 0)
        trace.commands = [.init(t: 0, pan: 50, tilt: 0, zoom: 0)]
        trace.samples = (0...100).map { n in .init(t: Double(n) * 0.02, pose: Pose(pan: Int((Double(n) * 0.02 * before * 2).rounded()), tilt: 0, zoom: 0)) }
        trace.learn(into: &map)
        XCTAssertGreaterThan(map.speed(.pan, step: 50), before * 1.3)
    }

    /// The motion test measures what each step really does and can hand that to the speed map.
    func testMotionProbeMeasuresSpeeds() async {
        let cam = SimulatedCamera()
        cam.speedScale = 1.5
        let probe = MotionProbe(camera: cam)
        probe.panSteps = [8, 32, 64]
        probe.tiltSteps = [8]
        probe.wideZoom = 1000
        probe.teleZoom = 3000
        probe.zoomSteps = [2, 4]
        probe.minHold = 0.4
        probe.maxHold = 0.6
        probe.measureZoomFalloff = false
        guard let report = await probe.run() else { return XCTFail("no report") }
        let pan32 = report.levels(.pan).first { $0.step == 32 }
        XCTAssertNotNil(pan32)
        XCTAssertEqual(pan32?.speed ?? 0, 32 * 4 * 1.5, accuracy: 32 * 4 * 1.5 * 0.12)
        XCTAssertEqual(report.levels(.zoom).count, 2)
        XCTAssertFalse(report.text.isEmpty)
        var map = SpeedMap()
        report.apply(to: &map)
        XCTAssertEqual(map.speed(.pan, step: 32), 32 * 4 * 1.5, accuracy: 32 * 4 * 1.5 * 0.12)
    }
}

final class MotionTestFollowUpTests: XCTestCase {
    /// The first motion test measured pan only up to step 32 and left every faster step at that speed.
    func testFlatTailIsRebuiltInProportion() {
        var map = SpeedMap()
        let xs = SpeedMap.anchors(.pan)
        var ys = xs.map { Double($0) * 7.4 }
        let k = xs.firstIndex(of: 32)!
        for i in (k + 1)..<ys.count { ys[i] = ys[i - 1] * 1.01 }
        map.setValues(.pan, ys)
        let fixed = map.repairingFlatTail()
        XCTAssertEqual(fixed.speed(.pan, step: 128), 128 * 7.4, accuracy: 5)
        XCTAssertEqual(fixed.step(.pan, for: 500), 500 / 7.4, accuracy: 2)
        // A healthy table is left alone.
        XCTAssertEqual(SpeedMap().repairingFlatTail(), SpeedMap())
    }

    /// Below step 4 the camera's own speed is uneven, so a glide never crawls there.
    func testStepperSkipsTheUnevenSlowestSteps() {
        var st = SteadyStepper(limit: 255, minMoving: 4)
        XCTAssertEqual(st.next(1.5, now: 0), 0)
        XCTAssertEqual(st.next(2.5, now: 0.1), 4)
        XCTAssertEqual(st.next(9, now: 0.2), 9)
    }

    func testApplyExtrapolatesAboveTheFastestStepTried() {
        var report = MotionProbeReport()
        report.levels = [4, 8, 32].map { ProbeLevel(axis: .pan, step: $0, speed: Double($0) * 7.4, rampTime: 0.5, wobble: 0, coast: 0) }
        var map = SpeedMap()
        report.apply(to: &map)
        XCTAssertEqual(map.speed(.pan, step: 255), 255 * 7.4, accuracy: 5)
    }
}

final class SecondMotionTestTests: XCTestCase {
    /// Nathan's camera: pan at step 32 runs 53% slower at zoom 11000 than at 1500.
    func testSpeedByZoomIsAllowedFor() {
        var map = SpeedMap()
        XCTAssertEqual(map.panTiltFactor(atZoom: 11000), 1)
        map.zoomSlowdown = SpeedMap.ZoomSlowdown(zoomedOut: 1500, zoomedIn: 11000, factor: 0.47)
        XCTAssertEqual(map.panTiltFactor(atZoom: 1500), 1, accuracy: 0.001)
        XCTAssertEqual(map.panTiltFactor(atZoom: 11000), 0.47, accuracy: 0.001)
        XCTAssertEqual(map.speed(.pan, step: 32, zoom: 11000), map.speed(.pan, step: 32) * 0.47, accuracy: 0.01)
        // Zoomed in, the same speed needs a higher step; zoom itself is unaffected.
        XCTAssertGreaterThan(map.step(.pan, for: 100, zoom: 11000), map.step(.pan, for: 100, zoom: 1500) * 1.8)
        XCTAssertEqual(map.step(.zoom, for: 1000, zoom: 8000), map.step(.zoom, for: 1000), accuracy: 0.001)
        // Old saved maps (no zoomSlowdown) still load.
        let old = try? JSONDecoder().decode(SpeedMap.self, from: JSONEncoder().encode(SpeedMap()))
        XCTAssertNotNil(old)
    }

    func testSpeedByZoomIsReadBackFromAnOldReport() {
        let text = "• Pan moves 53% slower when zoomed in than zoomed out at the same step. That's the camera's"
        let z = MotionProbeReport.zoomSlowdown(fromText: text)
        XCTAssertEqual(z?.factor ?? 0, 0.47, accuracy: 0.001)
        XCTAssertNil(MotionProbeReport.zoomSlowdown(fromText: "nothing here"))
    }

    /// The pan curve bends upward above step 64 but each single step is still a small change: no warning.
    /// Zoom's top steps are each 25–33% apart: that's flagged.
    func testFindingsFlagSingleStepJumpsNotACurve() {
        var report = MotionProbeReport()
        let pan: [(Int, Double)] = [(8, 59.8), (16, 116.8), (32, 232.6), (64, 459.6), (80, 937.3), (96, 1359.8)]
        let zoom: [(Int, Double)] = [(11, 1854.8), (12, 2352.1), (13, 2952.7), (14, 3917.8)]
        report.levels = pan.map { ProbeLevel(axis: .pan, step: $0.0, speed: $0.1, rampTime: 0.7, wobble: 2, coast: 0) }
            + zoom.map { ProbeLevel(axis: .zoom, step: $0.0, speed: $0.1, rampTime: 0.8, wobble: 2, coast: 0) }
        let f = report.findings
        XCTAssertFalse(f.contains { $0.hasPrefix("Pan: one step") }, f.joined(separator: "\n"))
        XCTAssertTrue(f.contains { $0.hasPrefix("Zoom: one step") }, f.joined(separator: "\n"))
    }

    /// A zoom is run at one steady step (a start and a stop), not eased through the coarse zoom steps.
    func testZoomRunsAtOneSteadyStep() async {
        let cam = SimulatedCamera()
        var c = MotionCalibration()
        c.latency = 0
        let engine = MoveEngine(camera: cam, calibration: c)
        let outcome = await engine.perform(Move(id: "z", name: "z", end: Pose(pan: 600, tilt: 0, zoom: 5000), duration: 3, easing: .silk))
        XCTAssertEqual(outcome, .arrived)
        guard let trace = engine.lastTrace else { return XCTFail("no trace") }
        let zoomSteps = Set(trace.commands.map(\.zoom).filter { $0 != 0 })
        XCTAssertEqual(zoomSteps.count, 1, "zoom used steps \(zoomSteps.sorted())")
        var changes = 0
        for (x, y) in zip(trace.commands, trace.commands.dropFirst()) where x.zoom != y.zoom { changes += 1 }
        XCTAssertLessThanOrEqual(changes, 2)
    }
}

final class CameraLagTests: XCTestCase {
    /// The real camera takes most of a second to reach a new speed. The glide sends each command early by the
    /// camera's lag, so the camera follows the plan and slows into the end point instead of overshooting.
    func testGlideAllowsForTheCamerasRamp() async {
        let cam = SimulatedCamera()
        cam.ramp = 0.25
        var c = MotionCalibration()
        c.latency = 0.3
        let engine = MoveEngine(camera: cam, calibration: c)
        let end = Pose(pan: 900, tilt: -300, zoom: 0)
        let sampler = Task { () -> (Int, Int) in
            var furthestPan = 0, furthestTilt = 0
            while !Task.isCancelled {
                let q = cam.pose
                furthestPan = max(furthestPan, q.pan)
                furthestTilt = min(furthestTilt, q.tilt)
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return (furthestPan, furthestTilt)
        }
        let outcome = await engine.perform(Move(id: "l", name: "l", end: end, duration: 3, easing: .swift))
        sampler.cancel()
        let (pan, tilt) = await sampler.value
        XCTAssertEqual(outcome, .arrived)
        guard let trace = engine.lastTrace else { return XCTFail("no trace") }
        // The glide alone ends close, and never goes past the end point (no coming back).
        XCTAssertLessThan(trace.analysis().endMiss, 45, trace.analysis().summary)
        XCTAssertLessThan(pan, 900 + 25, "pan overshot to \(pan)")
        XCTAssertGreaterThan(tilt, -300 - 25, "tilt overshot to \(tilt)")
    }

    /// A zoom that takes a while to reach full speed must not be sped up mid-zoom and run past the end
    /// (0.11.3 measured the still-ramping zoom as "slow", picked a faster step and overshot by a quarter).
    func testZoomDoesNotOvershootWithASlowRamp() async {
        let cam = SimulatedCamera()
        cam.ramp = 0.3
        var c = MotionCalibration()
        c.latency = 0.3
        let engine = MoveEngine(camera: cam, calibration: c)
        let start = await engine.perform(Move(id: "a", name: "a", end: Pose(pan: 0, tilt: 0, zoom: 8000), duration: 3, easing: .swift))
        XCTAssertEqual(start, .arrived)
        let sampler = Task { () -> Int in
            var lowest = Int.max
            while !Task.isCancelled {
                lowest = min(lowest, cam.pose.zoom)
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return lowest
        }
        let outcome = await engine.perform(Move(id: "w", name: "w", end: Pose(pan: 400, tilt: 0, zoom: 1000), duration: 3, easing: .swift))
        sampler.cancel()
        let lowest = await sampler.value
        XCTAssertEqual(outcome, .arrived)
        XCTAssertGreaterThan(lowest, 1000 - 300, "zoom ran past the end point to \(lowest)")
        if let trace = engine.lastTrace {
            // Never sped up mid-zoom (it may only slow down).
            let used = trace.commands.map { abs($0.zoom) }.filter { $0 != 0 }
            XCTAssertEqual(used, used.sorted(by: >), "zoom steps \(used)")
        }
    }
}

final class ZoomFalloffTests: XCTestCase {
    func testTheZoomHasALowerTopSpeedNearTele() {
        var map = SpeedMap()
        let top = map.speed(.zoom, step: 15)
        XCTAssertEqual(map.zoomTopSpeed(atZoom: 4000), top, accuracy: 0.01)
        XCTAssertEqual(map.zoomTopSpeed(atZoom: 16384), top * 0.25, accuracy: 0.01)
        // Fast steps are capped near tele, slow ones are not.
        XCTAssertEqual(map.speed(.zoom, step: 15, zoom: 16384), top * 0.25, accuracy: 0.01)
        XCTAssertEqual(map.speed(.zoom, step: 15, zoom: 16384), map.speed(.zoom, step: 13, zoom: 16384), accuracy: 0.01)
        XCTAssertEqual(map.speed(.zoom, step: 1, zoom: 16384), map.speed(.zoom, step: 1), accuracy: 0.01)
        XCTAssertEqual(map.speed(.zoom, step: -15, zoom: 16384), -top * 0.25, accuracy: 0.01)
        // Asking for more than the cap gets the slowest step that reaches it, not the top step.
        XCTAssertLessThan(map.step(.zoom, for: 5000, zoom: 16384), 5)
        XCTAssertEqual(map.step(.zoom, for: 500, zoom: 16384), map.step(.zoom, for: 500), accuracy: 0.001)
        // A fast step seen running slower than the cap lowers it; a slow step at its table speed leaves it alone.
        map.learnZoomCap(at: 16384, step: 15, measured: top * 0.15)
        XCTAssertLessThan(map.zoomTopSpeed(atZoom: 16384), top * 0.25)
        let before = map.zoomCap
        map.learnZoomCap(at: 15000, step: 1, measured: map.speed(.zoom, step: 1) * 0.95)
        XCTAssertEqual(map.zoomCap, before)
        // Saved maps from 0.11.6 (with the old `zoomFalloff`) still load, and the old field is ignored.
        var json = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(SpeedMap())) as! [String: Any]
        json["zoomFalloff"] = [1, 1, 1, 1, 1, 1, 0.5, 0.3, 0.1]
        let old = try? JSONDecoder().decode(SpeedMap.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNotNil(old)
        XCTAssertNil(old?.zoomCap)
    }

    /// Nathan's "Pulpit close" (2026-12-06 10:08, on 0.11.6): zoom 9258 to 16384 in 4.5 s. 0.11.6 started at
    /// step 15 (a mid-range surge), dropped to step 1 (a crawl), ran out of time 2,000 short, paused, and zoomed
    /// again. Now the zoom runs at one calmer step and keeps going until it's close.
    func testZoomToTeleIsOneSteadyRunThatFinishesClose() async {
        let cam = SimulatedCamera()
        cam.ramp = 0.25
        cam.zoomMax = 16384
        let map = SpeedMap()
        cam.zoomCap = { map.zoomTopSpeed(atZoom: $0) }
        var c = MotionCalibration()
        c.latency = 0.3
        let engine = MoveEngine(camera: cam, calibration: c)
        _ = await engine.perform(Move(id: "a", name: "a", end: Pose(pan: 0, tilt: 0, zoom: 9258), duration: 3, easing: .swift))
        let outcome = await engine.perform(Move(id: "p", name: "p", end: Pose(pan: 0, tilt: -225, zoom: 16384), duration: 4.5, easing: .swift))
        XCTAssertEqual(outcome, .arrived)
        guard let trace = engine.lastTrace, let end = trace.samples.last else { return XCTFail("no trace") }
        XCTAssertLessThan(abs(end.pose.zoom - 16384), 400, "glide ended at zoom \(end.pose.zoom)")
        // One step, never the top step, and no drop to a crawl.
        let zoomSteps = Set(trace.commands.map(\.zoom).filter { $0 != 0 })
        XCTAssertLessThanOrEqual(zoomSteps.count, 2, "zoom steps \(zoomSteps.sorted())")
        XCTAssertLessThan(zoomSteps.max() ?? 0, 15)
        XCTAssertGreaterThan(zoomSteps.min() ?? 0, 3)
        // The zoom isn't stopped and restarted.
        let z = trace.commands.map(\.zoom)
        if let first = z.firstIndex(where: { $0 != 0 }), let last = z.lastIndex(where: { $0 != 0 }) {
            XCTAssertFalse(z[first...last].contains(0), "zoom stopped mid-run")
        }
        XCTAssertEqual(trace.analysisAxis, .tilt)
        // Tilt and zoom start together and stop together (0.13): the tilt is timed to the zoom.
        func span(_ f: (MoveTrace.Command) -> Int) -> (Double, Double)? {
            guard let a = trace.commands.first(where: { f($0) != 0 }),
                  let i = trace.commands.lastIndex(where: { f($0) != 0 }), i + 1 < trace.commands.count else { return nil }
            return (a.t, trace.commands[i + 1].t)
        }
        if let tz = span({ $0.zoom }), let tt = span({ $0.tilt }) {
            XCTAssertLessThan(abs(tz.0 - tt.0), 0.25, "zoom \(tz) tilt \(tt)")
            XCTAssertLessThan(abs(tz.1 - tt.1), 0.8, "zoom \(tz) tilt \(tt)")
        } else { XCTFail("no zoom or tilt run") }
    }

    func testProbeMeasuresTheFalloff() {
        // Readings every 0.1 s from a zoom at 2000 u/s that slows linearly above 10240 to 30% at 16384.
        var run: [(t: Double, zoom: Double)] = []
        var z = 7000.0, t = 0.0
        while z < 16384 {
            run.append((t, z))
            let f = z <= 10240 ? 1 : 1 - 0.7 * (z - 10240) / 6144
            z += 2000 * f * 0.1
            t += 0.1
            if t > 30 { break }
        }
        guard let f = MotionProbe.falloff(run) else { return XCTFail("no falloff") }
        XCTAssertEqual(f.count, SpeedMap.zoomPositions.count)
        XCTAssertEqual(f[4], 1, accuracy: 0.05)
        XCTAssertEqual(f[7], 1 - 0.7 * (14336 - 10240) / 6144, accuracy: 0.12)
        XCTAssertLessThan(f[8], 0.55)
    }

    func testFalloffIsAShareOfTheTablesTopSpeed() {
        // The zoom runs 3000 u/s mid-range but the table's fastest step says 2000: the cap is relative to 2000
        // (what SpeedMap multiplies it by), so where the zoom still does 2000+ it isn't capped at all.
        var run: [(t: Double, zoom: Double)] = []
        var z = 7000.0, t = 0.0
        while z < 16384 {
            run.append((t, z))
            let f = z <= 10240 ? 1 : 1 - 0.7 * (z - 10240) / 6144
            z += 3000 * f * 0.1
            t += 0.1
            if t > 30 { break }
        }
        guard let f = MotionProbe.falloff(run, top: 2000) else { return XCTFail("no falloff") }
        XCTAssertEqual(f[5], 1, accuracy: 0.05)
        XCTAssertEqual(f[7], min(1.5 * (1 - 0.7 * (14336 - 10240) / 6144), 1), accuracy: 0.15)
        XCTAssertEqual(f[8], 1.5 * 0.3, accuracy: 0.15)
    }
}


final class EcammRemoteTests: XCTestCase {
    func testScalarUnwrapsOneElementArray() {
        XCTAssertEqual(EcammRemoteParse.scalar(Data(#"["Allowed"]"#.utf8)), "Allowed")
        XCTAssertEqual(EcammRemoteParse.scalar(Data(#""ABC-123""#.utf8)), "ABC-123")
        XCTAssertEqual(EcammRemoteParse.scalar(Data("Pending\n".utf8)), "Pending")
        XCTAssertEqual(EcammRemoteParse.scalar(Data("[]".utf8)), "")
    }

    func testSceneListFlattensGroups() {
        let json = """
        {"items":[
          {"UUID":"A","title":"Walk-in","CURRENT":true},
          {"UUID":"G","title":"Service","Group":true,"Children":[
            {"UUID":"B","title":"Sermon"},
            {"UUID":"C","title":" Prayer "}
          ]},
          {"title":"no id"}
        ]}
        """
        let scenes = EcammRemoteParse.scenes(Data(json.utf8))
        XCTAssertEqual(scenes, [
            EcammScene(id: "A", name: "Walk-in"),
            EcammScene(id: "B", name: "Sermon", group: "Service"),
            EcammScene(id: "C", name: "Prayer", group: "Service"),
        ])
        XCTAssertEqual(scenes[1].label, "Service - Sermon")
        XCTAssertEqual(EcammRemoteParse.scenes(Data(#"[{"UUID":"X","name":"Bare"}]"#.utf8)).first?.name, "Bare")
    }

    func testSceneMatching() {
        let s = EcammScene(id: "B", name: "Sermon", group: "Service")
        XCTAssertTrue(s.matches("sermon"))
        XCTAssertTrue(s.matches(" Sermon "))
        XCTAssertTrue(s.matches("Service - Sermon"))
        XCTAssertFalse(s.matches("Sermon Close"))
        XCTAssertFalse(s.matches(nil))
        XCTAssertFalse(s.matches(""))
    }

    func testFollowerIgnoresFirstSceneAndRepeats() {
        var f = SceneFollower()
        let a = EcammScene(id: "A", name: "Walk-in")
        let b = EcammScene(id: "B", name: "Sermon")
        XCTAssertEqual(f.observe(a, at: 0), .baseline)
        XCTAssertEqual(f.observe(a, at: 1), .unchanged)
        XCTAssertEqual(f.observe(b, at: 2), .changed)
        XCTAssertEqual(f.observe(b, at: 3), .unchanged)
        f.reset()
        XCTAssertEqual(f.observe(b, at: 4), .baseline)
    }

    func testFollowerSkipsPTZFlowsOwnSwitch() {
        var f = SceneFollower(ownSwitchWindow: 8)
        let a = EcammScene(id: "A", name: "Walk-in")
        let b = EcammScene(id: "B", name: "Sermon")
        let c = EcammScene(id: "C", name: "Prayer")
        _ = f.observe(a, at: 0)
        // Stream Deck → /scene/Sermon: PTZ Flow switched Ecamm and started the move itself.
        f.willSwitch(to: "sermon", at: 10)
        XCTAssertEqual(f.observe(b, at: 10.6), .ownSwitch)
        // Then someone clicks Prayer in Ecamm, and back to Sermon: both are real changes.
        XCTAssertEqual(f.observe(c, at: 12), .changed)
        XCTAssertEqual(f.observe(b, at: 13), .changed)
    }

    func testFollowerOwnSwitchExpires() {
        var f = SceneFollower(ownSwitchWindow: 8)
        _ = f.observe(EcammScene(id: "A", name: "Walk-in"), at: 0)
        f.willSwitch(to: "Sermon", at: 1)
        // Ecamm never got there (switch failed); much later someone picks Sermon in Ecamm.
        XCTAssertEqual(f.observe(EcammScene(id: "B", name: "Sermon"), at: 30), .changed)
    }

    func testFollowerOtherSceneDuringOwnSwitchStillMoves() {
        var f = SceneFollower()
        _ = f.observe(EcammScene(id: "A", name: "Walk-in"), at: 0)
        f.willSwitch(to: "Sermon", at: 1)
        XCTAssertEqual(f.observe(EcammScene(id: "C", name: "Prayer"), at: 1.5), .changed)
    }

    func testClientURLEncodesSpacesAsPercent20() {
        let c = EcammRemoteClient(port: 52_000, clientID: "id")
        XCTAssertEqual(c.url("setScene", query: ["id": "A B+C"])?.absoluteString,
                       "http://127.0.0.1:52000/setScene?id=A%20B%2BC")
        XCTAssertEqual(c.url("getCurrentScene")?.absoluteString, "http://127.0.0.1:52000/getCurrentScene")
    }
}

final class FramePacerTests: XCTestCase {
    /// Frames sent every 1/60 s but delivered with network jitter come out evenly spaced again.
    func testJitteryArrivalsComeOutEven() {
        var pacer = FramePacer(latency: 0.05)
        let interval = 1.0 / 60
        let jitter: [Double] = [0, 0.012, 0.001, 0.02, 0.003, 0.0, 0.015, 0.002, 0.018, 0.004]
        var shown: [Double] = []
        for i in 0..<200 {
            let sent = 5000 + Double(i) * interval
            let arrival = 100 + Double(i) * interval + jitter[i % jitter.count]
            let at = pacer.presentationTime(source: sent, arrival: arrival)
            XCTAssertGreaterThanOrEqual(at, arrival)
            shown.append(at)
        }
        for (a, b) in zip(shown, shown.dropFirst()) {
            XCTAssertEqual(b - a, interval, accuracy: 1e-6)
        }
    }

    func testNoTimestampShowsImmediately() {
        var pacer = FramePacer()
        XCTAssertEqual(pacer.presentationTime(source: nil, arrival: 42), 42)
    }

    func testOneLateFrameDoesNotAddDelay() {
        var pacer = FramePacer(latency: 0.05)
        _ = pacer.presentationTime(source: 0, arrival: 10)
        let offset = pacer.offset
        // Arrives 80 ms late: shown now, but the timing stays as it was.
        XCTAssertEqual(pacer.presentationTime(source: 0.1, arrival: 10.18), 10.18)
        XCTAssertEqual(pacer.offset, offset)
        XCTAssertEqual(pacer.presentationTime(source: 0.2, arrival: 10.2), 10.25, accuracy: 1e-9)
    }

    func testStaysLateReanchors() {
        var pacer = FramePacer(latency: 0.05)
        _ = pacer.presentationTime(source: 0, arrival: 10)
        var last = 0.0
        for i in 1...FramePacer.lateRunLimit {
            last = pacer.presentationTime(source: Double(i) * 0.02, arrival: 10 + Double(i) * 0.02 + 0.2)
        }
        let arrival = 10 + Double(FramePacer.lateRunLimit) * 0.02 + 0.2
        XCTAssertEqual(last, arrival + 0.05, accuracy: 1e-9)
    }

    func testStreamRestartReanchors() {
        var pacer = FramePacer(latency: 0.05)
        _ = pacer.presentationTime(source: 1000, arrival: 10)
        XCTAssertEqual(pacer.presentationTime(source: 5, arrival: 10.02), 10.07, accuracy: 1e-9)
    }

    func testExtraSlackIsTrimmed() {
        var pacer = FramePacer(latency: 0.05)
        _ = pacer.presentationTime(source: 0, arrival: 10)
        // The network got faster by 100 ms: after a window of frames the delay comes back down to 50 ms.
        var at = 0.0
        var arrival = 0.0
        for i in 1...(FramePacer.slackWindowSize + 1) {
            arrival = 10 + Double(i) * 0.02 - 0.1
            at = pacer.presentationTime(source: Double(i) * 0.02, arrival: arrival)
        }
        XCTAssertEqual(at - arrival, 0.05, accuracy: 1e-6)
    }

    func testNDITimestampSeconds() {
        XCTAssertNil(NDIVideoFrame.seconds(fromNDITimestamp: 0))
        XCTAssertNil(NDIVideoFrame.seconds(fromNDITimestamp: Int64.max))
        XCTAssertEqual(NDIVideoFrame.seconds(fromNDITimestamp: 15_000_000) ?? 0, 1.5, accuracy: 1e-9)
    }
}

final class SceneMapTests: XCTestCase {
    func testSeveralScenesShareOneShot() {
        var map = SceneMap()
        map.set("pulpit", for: EcammScene(id: "1", name: "Sermon"))
        map.set("pulpit", for: EcammScene(id: "2", name: "Sermon + notes"))
        map.set("wide", for: EcammScene(id: "3", name: "Walk-in"))
        XCTAssertEqual(map.moveID(forScene: "sermon + NOTES "), "pulpit")
        XCTAssertEqual(map.moveID(for: EcammScene(id: "1", name: "Sermon")), "pulpit")
        XCTAssertEqual(map.scenes(using: "pulpit"), ["Sermon", "Sermon + notes"])
        // Re-pointing and clearing a scene.
        map.set("wide", for: EcammScene(id: "2", name: "Sermon + notes"))
        XCTAssertEqual(map.scenes(using: "pulpit"), ["Sermon"])
        map.set(nil, for: EcammScene(id: "3", name: "Walk-in"))
        XCTAssertNil(map.moveID(forScene: "Walk-in"))
        map.removeMove("wide")
        XCTAssertNil(map.moveID(forScene: "Sermon + notes"))
        XCTAssertEqual(map.links.count, 1)
    }

    func testMigratesFromMoveSceneNames() {
        let moves = [
            Move(id: "a", name: "Wide", ecammScene: "Walk-in", end: .home, duration: 3, easing: .silk),
            Move(id: "b", name: "Pulpit", ecammScene: " Sermon ", end: .home, duration: 3, easing: .silk),
            Move(id: "c", name: "Spare", end: .home, duration: 3, easing: .silk),
            Move(id: "d", name: "Dup", ecammScene: "sermon", end: .home, duration: 3, easing: .silk),
        ]
        let map = SceneMap.migrating(from: moves)
        XCTAssertEqual(map.links.map(\.scene), ["Walk-in", "Sermon"])
        XCTAssertEqual(map.moveID(forScene: "SERMON"), "b")
    }

    func testFollowsEcammIDsAndRenames() {
        var map = SceneMap(links: [.init(scene: "Sermon", moveID: "pulpit")])
        // Linked by name until Ecamm's list arrives; then it learns the id...
        XCTAssertTrue(map.refresh(from: [EcammScene(id: "U1", name: "Sermon", group: "Service")]))
        XCTAssertEqual(map.links.first?.sceneID, "U1")
        XCTAssertFalse(map.refresh(from: [EcammScene(id: "U1", name: "Sermon")]))
        // ...and follows a rename in Ecamm.
        XCTAssertTrue(map.refresh(from: [EcammScene(id: "U1", name: "Message")]))
        XCTAssertEqual(map.moveID(forScene: "Message"), "pulpit")
        XCTAssertEqual(map.moveID(for: EcammScene(id: "U1", name: "Anything")), "pulpit")
        // Group label still matches a link made by name.
        let named = SceneMap(links: [.init(scene: "Service - Prayer", moveID: "p")])
        XCTAssertEqual(named.moveID(for: EcammScene(id: "U9", name: "Prayer", group: "Service")), "p")
    }

    func testRemoteStateCarriesSceneShots() throws {
        let state = RemoteState(version: "0.15.0", connected: true, running: nil, progress: 0, lastMove: nil, scene: "Sermon",
                                tracking: false, power: nil, focusMode: "Manual", scenes: ["Sermon"], moves: [],
                                sceneShots: ["Sermon": "pulpit", "Sermon + notes": "pulpit"])
        let back = try JSONDecoder().decode(RemoteState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(back.sceneShots?["Sermon + notes"], "pulpit")
    }
}
