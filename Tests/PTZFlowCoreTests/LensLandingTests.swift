import XCTest
@testable import PTZFlowCore

/// A camera that only records what it is told, in order, and answers focus inquiries from a script.
final class RecordingCamera: PTZCamera, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    var commands: [String] { lock.lock(); defer { lock.unlock() }; return log }
    var pose = Pose(pan: 0, tilt: 0, zoom: 0)
    /// Like the BirdDog after a zoom direct: a focus position is refused until the zoom is driven.
    var focusBlocked = false
    var held: Int?
    /// What the lens reads as its focus (set by the test, as if the camera had carried it there).
    var focus: Int?

    private func note(_ s: String) { lock.lock(); log.append(s); lock.unlock() }

    func readPose() async -> Pose? { pose }
    func drive(panSpeed: Int, tiltSpeed: Int, zoomSpeed: Int) { if zoomSpeed != 0 { note("zoomDrive \(zoomSpeed)") } }
    func stopAll() {}
    func setAutoFocus(_ on: Bool) {}
    func onePushFocus() { note("onePush") }
    func moveAbsolute(to pose: Pose, speed: Int) {}
    func setPower(_ on: Bool) {}
    func readPower() async -> Bool? { true }
    func readFocus() async -> Int? { focus }
    func setFocus(_ position: Int) { note("setFocus \(position)"); focus = position }
    func zoomTo(_ zoom: Int) { note("zoomTo \(zoom)"); held = zoom }
    var zoomHeldAt: Int? { held }
    func pullFocus(_ position: Int) -> Bool {
        guard !focusBlocked else { return false }
        note("pullFocus \(position)")
        focus = position + carried
        return true
    }
    func releaseZoomHold() async { note("release"); held = nil; focusBlocked = false }
    /// What the camera adds to a focus position while the zoom direct that follows it runs.
    var carried = 0
}

final class LensLandingTests: XCTestCase {
    /// Measured on the X1 Ultra on 12-31 at the wide shot (zoom direct 9269, which rests at a reading of 9122).
    static let wide = [FocusCarry(zoom: 9405, carry: -70), FocusCarry(zoom: 8691, carry: 104), FocusCarry(zoom: 9552, carry: -108),
                       FocusCarry(zoom: 8838, carry: 73), FocusCarry(zoom: 9552, carry: -108)]

    func testCarryLineMatchesTheMeasuredLens() {
        let line = FocusCarryMath.line(Self.wide, target: 9269)
        XCTAssertEqual(line?.slope ?? 0, -0.249, accuracy: 0.01)
        // Where nothing is left to carry: the reading the lens has on this shot's landing.
        XCTAssertEqual(Double(FocusCarryMath.restZoom(Self.wide, target: 9269) ?? 0), 9122, accuracy: 6)
        XCTAssertEqual(FocusCarryMath.carry(Self.wide, target: 9269, from: 9405), -70, accuracy: 3)
        XCTAssertEqual(FocusCarryMath.carry(Self.wide, target: 9269, from: 8838), 73, accuracy: 4)
    }

    func testNothingMeasuredMeansNothingAssumed() {
        XCTAssertEqual(FocusCarryMath.carry([], target: 9269, from: 9000), 0)
        XCTAssertNil(FocusCarryMath.restZoom([], target: 9269))
        // One measurement: the usual slope for that part of the zoom range, through that point.
        let one = [FocusCarry(zoom: 9405, carry: -70)]
        XCTAssertEqual(FocusCarryMath.carry(one, target: 9269, from: 9405), -70, accuracy: 0.01)
        XCTAssertEqual(FocusCarryMath.carry(one, target: 9269, from: 9305), -70 - 100 * FocusCarryMath.defaultSlope(atZoom: 9269), accuracy: 0.01)
        XCTAssertEqual(FocusCarryMath.defaultSlope(atZoom: 15567), -0.53, accuracy: 0.01)
        // Measurements all at one zoom reading say nothing about the slope.
        let same = [FocusCarry(zoom: 9405, carry: -70), FocusCarry(zoom: 9405, carry: -72)]
        XCTAssertEqual(FocusCarryMath.line(same, target: 9269)?.slope ?? 0, FocusCarryMath.defaultSlope(atZoom: 9269), accuracy: 1e-9)
    }

    func testFocusDifferencesWrapAround16Bits() {
        XCTAssertEqual(FocusCarryMath.wrap(126 - 65500), 162)
        XCTAssertEqual(FocusCarryMath.wrap(65500 - 126), -162)
        XCTAssertEqual(FocusCarryMath.wrap(62800 - 62792), 8)
    }

    func testSavedFocusGoesAheadOfTheZoomDirectLessWhatTheCameraAdds() {
        let cam = RecordingCamera()
        let engine = MoveEngine(camera: cam)
        engine.focusCarry = [9269: Self.wide]
        XCTAssertTrue(engine.finishZoom(at: 9405, on: 9269, focus: 62792))
        // The camera will take 70 off while the zoom direct runs, so 70 more is sent first.
        XCTAssertEqual(cam.commands.count, 2)
        XCTAssertEqual(cam.commands.last, "zoomTo 9269")
        let sent = Int(cam.commands[0].split(separator: " ")[1]) ?? 0
        XCTAssertEqual(Double(sent), 62862, accuracy: 3)
    }

    func testNothingIsSentWhenTheLensAlreadyRestsOnTheShot() {
        let cam = RecordingCamera()
        cam.held = 9269
        let engine = MoveEngine(camera: cam)
        XCTAssertFalse(engine.finishZoom(at: 9269, on: 9269, focus: 62792))
        XCTAssertTrue(cam.commands.isEmpty)
    }

    func testEveryLandingEndsWithTheZoomDirectEvenFromCloseBy() {
        // 0.15.9 left the zoom wherever the drive stopped when that was within 48 units, which is a different
        // place from where the zoom direct puts it: the same saved focus was sharp on one recall and soft on the next.
        let cam = RecordingCamera()
        let engine = MoveEngine(camera: cam)
        XCTAssertTrue(engine.finishZoom(at: 9260, on: 9269))
        XCTAssertEqual(cam.commands, ["zoomTo 9269"])
    }

    func testRefusedFocusStillFinishesTheZoom() {
        let cam = RecordingCamera()
        cam.held = 9000
        cam.focusBlocked = true
        let engine = MoveEngine(camera: cam)
        XCTAssertTrue(engine.finishZoom(at: 9000, on: 9269, focus: 62792))
        XCTAssertEqual(cam.commands, ["zoomTo 9269"])
    }

    func testLandingIsReadOnceAndRememberedWithoutAnotherFocusCommand() async {
        let cam = RecordingCamera()
        let engine = MoveEngine(camera: cam)
        engine.focusCarry = [9269: Self.wide]
        cam.carried = -68 // the camera carries it to 2 off the saved point: well inside the sharp window
        engine.finishZoom(at: 9405, on: 9269, focus: 62792)
        let landed = await engine.settleFocus(on: 62792, zoom: 9269)
        XCTAssertEqual(Double(landed ?? 0), 62794, accuracy: 2)
        XCTAssertEqual(cam.commands.count, 2, "no second focus command, no One Push: \(cam.commands)")
        XCTAssertEqual(engine.focusCarry[9269]?.count, 6)
        XCTAssertEqual(engine.focusCarry[9269]?.last?.zoom, 9405)
    }

    func testFirstLandingOnAShotIsPutRightOnceAndLearned() async {
        let cam = RecordingCamera()
        cam.carried = -70 // the camera takes 70 off on the way from 9405 to the landing
        cam.pose = Pose(pan: 0, tilt: 0, zoom: 9405)
        let engine = MoveEngine(camera: cam)
        engine.finishZoom(at: 9405, on: 9269, focus: 62792) // nothing known yet: the saved focus itself goes first
        XCTAssertEqual(cam.commands, ["pullFocus 62792", "zoomTo 9269"])
        let landed = await engine.settleFocus(on: 62792, zoom: 9269)
        // Found 70 off, so the landing is done again with those 70 allowed for; no forced focus position.
        XCTAssertEqual(landed, 62792)
        XCTAssertEqual(cam.commands, ["pullFocus 62792", "zoomTo 9269", "release", "pullFocus 62862", "zoomTo 9269"])
        XCTAssertEqual(engine.focusCarry[9269], [FocusCarry(zoom: 9405, carry: -70), FocusCarry(zoom: 9405, carry: -70)])
    }

    func testMissedFocusIsForcedWhenThereIsNoZoomToRedo() async {
        let cam = RecordingCamera()
        cam.focus = 62700
        let engine = MoveEngine(camera: cam)
        let landed = await engine.settleFocus(on: 62792)
        XCTAssertEqual(landed, 62792)
        XCTAssertEqual(cam.commands, ["setFocus 62792"])
    }

    func testZoomCountsAsAtRestOnlyAfterReadingStillForAWhile() {
        func sample(_ t: Double, _ zoom: Int) -> MoveTrace.Sample { MoveTrace.Sample(t: t, pose: Pose(pan: 0, tilt: 0, zoom: zoom)) }
        // Stopped at t = 4.0 and still coasting out: 9122, 8974, then 8838 from 4.45 on.
        let coasting = [sample(4.15, 9122), sample(4.30, 8974), sample(4.45, 8838), sample(4.60, 8838)]
        XCTAssertFalse(MoveEngine.zoomAtRest(coasting, since: 4.0))
        XCTAssertTrue(MoveEngine.zoomAtRest(coasting + [sample(4.75, 8838)], since: 4.0))
        // Readings from before the stop don't count, however still they were.
        XCTAssertFalse(MoveEngine.zoomAtRest([sample(3.0, 9122), sample(3.5, 9122), sample(4.05, 9122)], since: 4.0))
    }

    func testShotTheLensAlreadyReadsAsIsNotZoomedAwayFrom() async {
        // After a restart the app doesn't know the lens rests on the shot's zoom direct; the camera answers with
        // the target. Driving to the learned rest reading (9122) from there would zoom out and back for nothing.
        let cam = RecordingCamera()
        cam.pose = Pose(pan: 0, tilt: 0, zoom: 9258)
        cam.focusBlocked = true
        cam.focus = 62792
        let engine = MoveEngine(camera: cam)
        engine.focusCarry = [9269: Self.wide]
        let outcome = await engine.perform(Move(id: "w", name: "w", end: Pose(pan: 0, tilt: 0, zoom: 9269), duration: 2, easing: .silk), focus: 62792)
        XCTAssertEqual(outcome, .arrived)
        XCTAssertEqual(cam.commands, ["zoomTo 9269"])
    }

    func testCarrySurvivesSavingAndLoading() throws {
        let data = try JSONEncoder().encode([9269: Self.wide])
        XCTAssertEqual(try JSONDecoder().decode([Int: [FocusCarry]].self, from: data), [9269: Self.wide])
    }
}
