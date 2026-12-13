import AppKit
import Foundation
import PTZFlowCore
import SwiftUI

enum FocusMode: String, CaseIterable, Identifiable {
    case manual = "Manual"
    case smoothAuto = "Smooth auto"
    case onePush = "One-push"
    var id: String { rawValue }
}

@MainActor
final class AppModel: ObservableObject {
    // Change these if the GitHub repository is renamed or moved.
    static let githubOwner = "ntschetterNY"
    static let githubRepo = "ptz-flow"

    @Published var cameraHost: String = UserDefaults.standard.string(forKey: "cameraHost") ?? ""
    @Published private(set) var connected = false
    @Published var moves: [Move]
    /// Which shot each Ecamm scene uses (several scenes can share a shot). Saved in UserDefaults "sceneMap".
    @Published private(set) var sceneMap = SceneMap()
    @Published private(set) var runningMoveID: String?
    /// The last move started (stays set after it arrives), so a Stream Deck key can stay lit.
    @Published private(set) var lastMoveID: String?
    /// The scene that's live in Ecamm: the last one PTZ Flow switched to, or the one Ecamm reports.
    @Published private(set) var activeScene: String?
    /// Scenes PTZ Flow has switched to before, offered in the Stream Deck plugin's dropdowns.
    private var knownScenes: [String] = UserDefaults.standard.stringArray(forKey: "knownScenes") ?? []
    @Published private(set) var progress: Double = 0
    @Published var focusMode: FocusMode = FocusMode(rawValue: UserDefaults.standard.string(forKey: "focusMode") ?? "") ?? .smoothAuto {
        didSet { UserDefaults.standard.set(focusMode.rawValue, forKey: "focusMode") }
    }
    /// One fixed lens focus position that every move goes to, unless the move has its own saved focus.
    /// While it's set, the camera never auto focuses or One Pushes on its own after a move.
    /// The zoom the fixed focus point was set at. In manual focus the BirdDog moves the focus with the zoom, so
    /// one focus position is only sharp near the zoom it was set at (measured 12-13: about 0.35 focus units per
    /// zoom unit at wide, twice that at tele, with a sharp window of about ±20).
    private var fixedFocusZoom: Int? = UserDefaults.standard.object(forKey: "fixedFocusZoom") as? Int {
        didSet {
            if let fixedFocusZoom { UserDefaults.standard.set(fixedFocusZoom, forKey: "fixedFocusZoom") }
            else { UserDefaults.standard.removeObject(forKey: "fixedFocusZoom") }
        }
    }
    /// How far (zoom units) from where it was set the fixed focus point is still used.
    static let fixedFocusZoomRange = 600

    /// The fixed focus point if it suits a shot at this zoom. One set before 0.15.9 has no zoom, so nothing
    /// says where it is sharp: it is never sent on its own (it blurred every other shot) until it is set again.
    func fixedFocus(forZoom zoom: Int?) -> Int? {
        guard let fixedFocus, let z = fixedFocusZoom, let zoom else { return nil }
        return abs(zoom - z) <= Self.fixedFocusZoomRange ? fixedFocus : nil
    }

    @Published private(set) var fixedFocus: Int? = UserDefaults.standard.object(forKey: "fixedFocus") as? Int {
        didSet {
            if let fixedFocus { UserDefaults.standard.set(fixedFocus, forKey: "fixedFocus") }
            else { UserDefaults.standard.removeObject(forKey: "fixedFocus") }
        }
    }
    @Published var isRecording = false
    @Published private(set) var availableUpdate: ReleaseInfo?
    @Published var updateDismissed = false
    @Published private(set) var log: [String] = []
    @Published private(set) var serverError: String?

    // Motion test and move records
    @Published private(set) var motionTestRunning = false
    @Published private(set) var motionTestProgress: Double = 0
    @Published private(set) var motionTestStatus = ""
    @Published private(set) var motionReport: String? = UserDefaults.standard.string(forKey: "motionReport")
    @Published private(set) var lastMoveSummary: String?
    private var motionTestTask: Task<Void, Never>?

    // AI tracking
    @Published private(set) var trackingEnabled = false
    @Published var trackingSettings: TrackingSettings {
        didSet {
            tracker.settings = trackingSettings
            if let data = try? JSONEncoder().encode(trackingSettings) { UserDefaults.standard.set(data, forKey: "trackingSettings") }
        }
    }
    @Published private(set) var trackedBox: CGRect?
    let video = VideoPipeline()
    private var tracker: TrackingController
    private var trackingTask: Task<Void, Never>?
    private var stoppingTracking = false
    private var lastZoom: Int?

    let updateChecker = UpdateChecker(owner: AppModel.githubOwner, repo: AppModel.githubRepo)
    private let store = MoveStore()
    private var camera: BirdDogCamera?
    private var engine: MoveEngine?
    private var moveTask: Task<Void, Never>?
    private var server: ControlServer?
    private var updateTimer: Timer?
    let autoUpdater = AutoUpdater()
    /// Sees scene changes made in Ecamm itself and runs the mapped move.
    let ecamm = EcammWatcher()

    init() {
        moves = store.load()
        let settings = UserDefaults.standard.data(forKey: "trackingSettings")
            .flatMap { try? JSONDecoder().decode(TrackingSettings.self, from: $0) } ?? TrackingSettings()
        trackingSettings = settings
        tracker = TrackingController(settings: settings)
        loadSceneMap()
        selectedMoveID = moves.first?.id
        video.onDetections = { [weak self] found in self?.observe(found) }
        video.findAndConnect(cameraHost: cameraHost)
        loadThumbnails()
        startServer()
        ecamm.onScene = { [weak self] scene, decision in self?.ecammWentTo(scene, decision) }
        ecamm.onScenes = { [weak self] scenes in
            guard let self else { return }
            if self.sceneMap.refresh(from: scenes) { self.saveSceneMap() }
        }
        ecamm.start()
        if !cameraHost.isEmpty { connect() }
        Task { await checkForUpdates() }
        // Opening the app is a safe moment to update (nothing is on air yet).
        if autoUpdater.enabled {
            autoUpdater.check(install: true) { [weak self] text in self?.addLog(text) }
        }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            Task { await self?.checkForUpdates() }
        }
    }

    // MARK: Camera

    func connect() {
        let host = cameraHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        UserDefaults.standard.set(host, forKey: "cameraHost")
        let cam = BirdDogCamera(host: host)
        camera = cam
        let calibration = Self.loadCalibration()
        // repairingFlatTail: the first motion test (0.11.0) left the untested fast steps flat, which would make a
        // fast move ask for the very top step.
        var map = UserDefaults.standard.data(forKey: "speedMap").flatMap { try? JSONDecoder().decode(SpeedMap.self, from: $0) }?
            .repairingFlatTail()
        // Motion tests before 0.11.3 measured the camera's speed by zoom but only wrote it into the report text.
        if map != nil, map?.zoomSlowdown == nil, let text = UserDefaults.standard.string(forKey: "motionReport"),
           let slowdown = MotionProbeReport.zoomSlowdown(fromText: text) {
            map?.zoomSlowdown = slowdown
            if let data = try? JSONEncoder().encode(map) { UserDefaults.standard.set(data, forKey: "speedMap") }
        }
        let engine = MoveEngine(camera: cam, calibration: calibration, speedMap: map)
        engine.onCalibrationLearned = { c in
            if let data = try? JSONEncoder().encode(c) { UserDefaults.standard.set(data, forKey: "motionCalibration") }
        }
        engine.onSpeedMapLearned = { m in
            if let data = try? JSONEncoder().encode(m) { UserDefaults.standard.set(data, forKey: "speedMap") }
        }
        engine.onTrace = { [weak self] trace in
            Task { @MainActor in self?.record(trace) }
        }
        self.engine = engine
        Task {
            let pose = await cam.readPose()
            connected = pose != nil
            addLog(pose != nil ? "Connected to camera at \(host)" : "No reply from \(host) on VISCA port 52381")
            lastZoom = pose?.zoom
            if let f = fixedFocus(forZoom: pose?.zoom) { cam.setFocus(f) } // start out at the fixed focus if it suits this shot
            if fixedFocus != nil, fixedFocusZoom == nil {
                addLog("The fixed focus point was set by an older version and isn't used any more. Set it again on the shot it belongs to.")
            }
        }
        if case .receiving = video.status {} else { video.findAndConnect(cameraHost: host) }
    }

    func run(moveID: String) {
        guard let move = moves.first(where: { $0.id == moveID }) else { return }
        play(move, label: move.name, runningID: move.id)
    }

    /// Recall preset 1...4 (the first four moves).
    func recallPreset(_ number: Int) {
        guard number >= 1, number <= moves.count, number <= 4 else { return }
        run(moveID: moves[number - 1].id)
    }

    /// The one path every move takes: Stream Deck, preset tiles, Play and Go all end up here.
    private func play(_ move: Move, label: String, runningID: String?) {
        guard let engine, let camera else {
            addLog("Can't move: camera not connected")
            return
        }
        moveTask?.cancel()
        runningMoveID = runningID
        if let runningID { lastMoveID = runningID }
        progress = 0
        addLog("Going to “\(label)”")
        let focus = focusMode
        let savedFocus = move.focus ?? fixedFocus(forZoom: move.end.zoom)
        let focusSent = FocusLatch()
        moveTask = Task { [weak self] in
            await self?.stopTracking(easeOut: true)
            if focus != .manual || savedFocus != nil { camera.setAutoFocus(false) } // hold focus during the move (no hunting mid-glide)
            // A saved focus is pulled as soon as the zoom stops, while pan and tilt are still finishing. Not
            // earlier: in manual focus the camera moves the focus along with the zoom, so a focus sent halfway
            // (0.15.7) was dragged off by the rest of the zoom.
            let outcome = await engine.perform(move, progress: { p in
                Task { @MainActor in self?.progress = p }
            }, zoomDone: {
                if let f = savedFocus, focusSent.claim() { camera.setFocus(f) }
            })
            guard let self, !Task.isCancelled, outcome != .cancelled else { return }
            if self.runningMoveID == runningID { self.runningMoveID = nil }
            switch outcome {
            case .arrived:
                self.addLog("Arrived: \(label)")
            case .sentWithoutFeedback:
                self.addLog("Sent to “\(label)” (camera didn't report its position, so this wasn't checked)")
            case let .stoppedShort(at):
                self.addLog("“\(label)” stopped short at pan \(at.pan), tilt \(at.tilt), zoom \(at.zoom). Try Go again; if it repeats, re-save the end point.")
            case .cancelled:
                break
            }
            if let f = savedFocus {
                // Again on arrival, after the landing's zoom (the camera waits for it), then checked against the
                // lens and sent again if it didn't get there (a lost UDP command, or a preset recalled elsewhere).
                camera.setFocus(f)
                let landed = await self.confirmFocus(f, camera: camera)
                guard !Task.isCancelled else { return }
                let what = move.focus != nil ? "the saved point for “\(label)”" : "the fixed focus point"
                self.addLog(landed.map { $0 == f || abs($0 - f) <= Self.focusTolerance
                    ? "Focus set to \(what) (\(f))"
                    : "Focus for “\(label)” ended at \(String($0)), not \(f)" } ?? "Focus sent to \(what) (couldn't read it back)")
                // In manual focus the camera moves focus with the zoom, and the zoom doesn't always stop at exactly
                // the same place (measured 12-13: up to 200 units off at tele, which is soft). In One Push mode the
                // saved point puts the lens next to the right focus and a One Push from there finishes the job.
                if focus == .onePush, !move.trackAfterArriving, !Task.isCancelled { await self.lockFocus(camera) }
            }
            if move.trackAfterArriving { self.startTracking(keepFocus: savedFocus != nil) }
            if focus != .manual, savedFocus == nil, !move.trackAfterArriving { await self.lockFocus(camera) }
            // Keep the preset's preview picture current (after focus has settled).
            if outcome == .arrived, let id = runningID, !move.trackAfterArriving {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self.saveThumbnail(for: id)
            }
        }
    }

    static func loadCalibration() -> MotionCalibration {
        // An older save keeps what it learned about the camera's speed but takes the newer, faster limits.
        (UserDefaults.standard.data(forKey: "motionCalibration")
            .flatMap { try? JSONDecoder().decode(MotionCalibration.self, from: $0) } ?? MotionCalibration()).upgraded()
    }

    func stop() {
        Task { await stopTracking(easeOut: false) }
        moveTask?.cancel()
        moveTask = nil
        runningMoveID = nil
        camera?.stopAll()
        addLog("Held position")
    }

    /// Top speed of the joystick and arrow keys, 0.1 ... 1. Lower gives finer control.
    @Published var jogSpeed: Double = UserDefaults.standard.object(forKey: "jogSpeed") as? Double ?? 0.5 {
        didSet { UserDefaults.standard.set(jogSpeed, forKey: "jogSpeed") }
    }

    /// Arrow-key nudge: a slow, steady creep while the key is held (dx, dy in -1...1).
    func nudge(dx: Double, dy: Double, zoom: Double = 0) {
        guard let camera else { return }
        if runningMoveID != nil || trackingEnabled { stop() }
        let fine = max(jogSpeed * 0.25, 0.04)
        camera.drive(panSpeed: Int((dx * 255 * fine).rounded()), tiltSpeed: Int((dy * 255 * fine).rounded()),
                     zoomSpeed: Int((zoom * 15 * max(fine * 2, 0.15)).rounded()))
    }

    /// Joystick input, -1...1 on each axis, with a response curve so small pushes creep.
    func jog(x: Double, y: Double, zoom: Double = 0) {
        guard let camera else { return }
        if runningMoveID != nil || trackingEnabled { stop() } // the operator takes over
        func curve(_ v: Double, _ limit: Double) -> Int {
            let shaped = (v < 0 ? -1 : 1) * pow(abs(v), 2)
            return Int((shaped * limit).rounded())
        }
        // Cubic response: the first half of the stick is very fine, the edge is full (jogSpeed-limited) speed.
        func fineCurve(_ v: Double, _ limit: Double) -> Int {
            let shaped = (v < 0 ? -1 : 1) * pow(abs(v), 3)
            return Int((shaped * limit * jogSpeed).rounded())
        }
        camera.drive(panSpeed: fineCurve(x, 255), tiltSpeed: fineCurve(-y, 200), zoomSpeed: curve(zoom, 10))
    }

    func releaseJog() {
        camera?.stopAll()
    }

    func applyFocusMode() {
        guard let camera else { return }
        if let f = fixedFocus(forZoom: lastZoom) { camera.setFocus(f); return }
        switch focusMode {
        case .manual: camera.setAutoFocus(false)
        case .smoothAuto, .onePush: Task { await lockFocus(camera) }
        }
    }

    /// Focuses once on the shot and then holds it. Continuous autofocus keeps re-checking and can hunt or
    /// drift on a still shot (and a camera that has just stopped moving), so instead the camera is put in
    /// manual focus, given a moment to settle, and told to do a single One Push focus. Focus then stays
    /// put until the next move.
    func lockFocus(_ camera: PTZCamera) async {
        lastRefocus = Date()
        camera.setAutoFocus(false)
        try? await Task.sleep(nanoseconds: 500_000_000) // let any wobble from stopping die away
        guard !Task.isCancelled else { return }
        camera.onePushFocus()
        try? await Task.sleep(nanoseconds: 1_500_000_000) // the lens takes about a second to find focus
    }

    /// Forgets what the app has learned about this camera's speeds and starts again from the defaults.
    func relearnCameraSpeeds() {
        UserDefaults.standard.removeObject(forKey: "speedMap")
        UserDefaults.standard.removeObject(forKey: "motionCalibration")
        engine?.calibration = MotionCalibration()
        engine?.speedMap = SpeedMap()
        addLog("Forgot the learned camera speeds. The next few moves will re-learn them.")
    }

    // MARK: Motion test and move records

    /// ~/Library/Logs/PTZ Flow
    static var logsFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PTZ Flow", isDirectory: true)
    }

    private static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f.string(from: date)
    }

    /// Saves a move's record as a CSV (the last 30 are kept) and shows its verdict.
    private func record(_ trace: MoveTrace) {
        let analysis = trace.analysis()
        lastMoveSummary = "Last move: " + analysis.summary
        addLog(lastMoveSummary ?? "")
        let folder = Self.logsFolder.appendingPathComponent("Moves", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Move \(Self.stamp(trace.startedAt)).csv")
        let header = "# \(analysis.summary)\n# from pan \(trace.from.pan) tilt \(trace.from.tilt) zoom \(trace.from.zoom) to pan \(trace.to.pan) tilt \(trace.to.tilt) zoom \(trace.to.zoom), \(trace.duration) s, \(trace.easing.label)\n"
        try? (header + trace.csv).write(to: file, atomically: true, encoding: .utf8)
        if let old = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter({ $0.pathExtension == "csv" }).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }), old.count > 30 {
            for url in old.dropFirst(30) { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Runs the motion test: about a minute and a half of the camera moving around where it is now, then back.
    func runMotionTest() {
        guard let camera, let engine else {
            addLog("Can't run the motion test: camera not connected")
            return
        }
        guard !motionTestRunning else { return }
        moveTask?.cancel()
        motionTestRunning = true
        motionTestProgress = 0
        motionTestStatus = "Starting"
        addLog("Motion test started. The camera will move for about a minute and a half.")
        let host = cameraHost
        motionTestTask = Task { [weak self] in
            let probe = MotionProbe(camera: camera)
            let report = await probe.run(host: host) { p, text in
                Task { @MainActor in
                    self?.motionTestProgress = p
                    self?.motionTestStatus = text
                }
            }
            await MainActor.run { self?.finishMotionTest(report, engine: engine) }
        }
    }

    func stopMotionTest() {
        motionTestTask?.cancel()
        camera?.stopAll()
    }

    private func finishMotionTest(_ report: MotionProbeReport?, engine: MoveEngine) {
        motionTestRunning = false
        motionTestTask = nil
        guard let report else {
            motionTestStatus = "Stopped"
            addLog("Motion test stopped before it finished; nothing was changed.")
            return
        }
        // Use what was measured: the real speed of every step, and the camera's real lag.
        var map = engine.speedMap
        report.apply(to: &map)
        engine.speedMap = map
        if let data = try? JSONEncoder().encode(map) { UserDefaults.standard.set(data, forKey: "speedMap") }
        let ramps = report.levels.filter { $0.axis == .pan && $0.speed > 0 }.map(\.rampTime).sorted()
        if !ramps.isEmpty {
            var c = engine.calibration
            c.latency = min(max(ramps[ramps.count / 2] / 2, 0.03), 0.4)
            engine.calibration = c
            if let data = try? JSONEncoder().encode(c) { UserDefaults.standard.set(data, forKey: "motionCalibration") }
        }
        let text = report.text
        motionReport = text
        UserDefaults.standard.set(text, forKey: "motionReport")
        try? FileManager.default.createDirectory(at: Self.logsFolder, withIntermediateDirectories: true)
        let file = Self.logsFolder.appendingPathComponent("Motion test \(Self.stamp(report.date)).txt")
        try? text.write(to: file, atomically: true, encoding: .utf8)
        motionTestStatus = "Done. Saved to Logs/PTZ Flow"
        addLog("Motion test finished. PTZ Flow now uses the measured speeds. Report: \(file.path)")
    }

    /// Opens the folder with the motion test reports and move records.
    func showLogsFolder() {
        try? FileManager.default.createDirectory(at: Self.logsFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Self.logsFolder)
    }

    /// How many speed readings the app has learned from so far.
    var learnedSamples: Int { engine?.speedMap.samples.reduce(0, +) ?? 0 }

    /// Turns the focus ring a little (the Nearer / Farther buttons). Switches to manual focus.
    func nudgeFocus(farther: Bool) {
        guard let camera else { return }
        camera.driveFocus(farther ? 2 : -2)
        Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            camera.driveFocus(0)
        }
    }

    /// Focus readings this close to the target count as there.
    static let focusTolerance = 12

    /// Waits for a focus sent with `setFocus` to arrive, reads the lens, and sends it again (up to twice) if it
    /// isn't there. Returns the last reading.
    func confirmFocus(_ f: Int, camera: BirdDogCamera) async -> Int? {
        var reading: Int?
        for attempt in 0..<3 {
            // Wait for any zoom the focus waits for, then for the lens itself (about a second).
            try? await Task.sleep(nanoseconds: UInt64((camera.focusDelay + 1.4) * 1_000_000_000))
            guard !Task.isCancelled else { return reading }
            reading = await readSteadyFocus(camera)
            // Focus positions wrap around 16 bits (a close-up at full tele reads just past 0).
            if let r = reading, abs(Int(Int16(truncatingIfNeeded: r &- f))) <= Self.focusTolerance { return r }
            if attempt < 2 { camera.setFocus(f) }
        }
        return reading
    }

    /// When the Refocus (One Push) last started; a focus read during it would stop it.
    private var lastRefocus = Date.distantPast

    /// Reads the lens focus until two readings in a row agree, so one stray reply (e.g. a late answer to a
    /// zoom inquiry, which looks just like a focus answer) can never be saved as a focus point.
    func readSteadyFocus(_ camera: PTZCamera) async -> Int? {
        // Let a One Push finish first: reading the focus sends a focus stop, which would end it early.
        let sinceRefocus = Date().timeIntervalSince(lastRefocus)
        if sinceRefocus < 2.5 { try? await Task.sleep(nanoseconds: UInt64((2.5 - sinceRefocus) * 1_000_000_000)) }
        var last: Int?
        for _ in 0..<8 {
            guard let v = await camera.readFocus() else { continue }
            if let last, abs(v - last) <= 32 { return v }
            last = v
        }
        return nil
    }

    /// Saves the lens's current focus as this move's focus point.
    func captureFocus(for moveID: String) {
        guard let camera else {
            addLog("Can't save focus: camera not connected")
            return
        }
        Task {
            // The focus only fits the shot it was taken on (the camera moves focus with the zoom). On 12-13 a
            // focus taken on the wide shot was saved into Pulpit close, which then always landed soft.
            if let move = moves.first(where: { $0.id == moveID }), let here = await camera.readPose(),
               abs(here.pan - move.end.pan) > 40 || abs(here.tilt - move.end.tilt) > 40 || abs(here.zoom - move.end.zoom) > 400 {
                addLog("Focus NOT saved: the camera isn't on “\(move.name)”. Go there first, get it sharp, then Save focus.")
                return
            }
            let value = await readSteadyFocus(camera)
            guard let i = moves.firstIndex(where: { $0.id == moveID }) else { return }
            guard let value else {
                addLog("Couldn't read the camera's focus, so it was NOT saved for “\(moves[i].name)”. Try again.")
                return
            }
            moves[i].focus = value
            saveMoves()
            camera.setFocus(value) // hold it right here (manual focus)
            addLog("Saved focus for “\(moves[i].name)” (\(value))")
        }
    }

    /// The camera preset number a move uses: the one chosen for it, else its place in the list.
    func cameraPresetNumber(for moveID: String) -> Int {
        guard let i = moves.firstIndex(where: { $0.id == moveID }) else { return 1 }
        return moves[i].cameraPreset ?? (i + 1)
    }

    /// Stores a move's end point (and its saved focus) in the camera's own preset slot, so Ecamm's BirdDog
    /// control can recall it. The camera has to be pointed there to store it, so this MOVES the camera.
    func storeOnCamera(_ moveID: String) {
        guard let engine, let camera, let move = moves.first(where: { $0.id == moveID }) else {
            addLog("Can't store presets: camera not connected")
            return
        }
        let number = cameraPresetNumber(for: moveID)
        stop()
        moveTask = Task { [weak self] in
            await self?.storeOne(move, number: number, engine: engine, camera: camera)
        }
    }

    /// Stores every move into the camera's presets, one after another.
    func storeAllOnCamera() {
        guard let engine, let camera else {
            addLog("Can't store presets: camera not connected")
            return
        }
        let list = moves.map { ($0, cameraPresetNumber(for: $0.id)) }
        stop()
        moveTask = Task { [weak self] in
            for (move, number) in list {
                guard !Task.isCancelled else { return }
                await self?.storeOne(move, number: number, engine: engine, camera: camera)
            }
            self?.addLog("Stored \(list.count) moves as camera presets")
        }
    }

    private func storeOne(_ move: Move, number: Int, engine: MoveEngine, camera: BirdDogCamera) async {
        addLog("Storing “\(move.name)” as camera preset \(number)…")
        let outcome = await engine.rush(to: move.end)
        guard !Task.isCancelled else { return }
        if outcome != .arrived {
            addLog("“\(move.name)” didn't reach its end point, so camera preset \(number) was NOT stored")
            return
        }
        if let f = move.focus ?? fixedFocus(forZoom: move.end.zoom) {
            camera.setFocus(f)
        } else {
            await lockFocus(camera)
        }
        try? await Task.sleep(nanoseconds: 1_200_000_000) // let the lens settle before it's memorised
        guard !Task.isCancelled else { return }
        camera.storePreset(max(number - 1, 0))
        try? await Task.sleep(nanoseconds: 500_000_000)
        addLog("Stored “\(move.name)” as camera preset \(number)")
    }

    /// Saves the lens's current focus as the fixed focus point every move goes to.
    func captureFixedFocus() {
        guard let camera else {
            addLog("Can't set the fixed focus: camera not connected")
            return
        }
        Task {
            let value = await readSteadyFocus(camera)
            guard let value else {
                addLog("Couldn't read the camera's focus, so the fixed focus was NOT set. Try again.")
                return
            }
            fixedFocus = value
            fixedFocusZoom = await camera.readPose()?.zoom
            camera.setFocus(value) // manual focus, held right here
            addLog("Fixed focus point set (\(value)). Moves without their own focus that end at about this zoom go to it; others focus on arrival.")
        }
    }

    /// Sends the lens back to the fixed focus point (Stream Deck: /focus/fixed).
    func goToFixedFocus() {
        guard let camera, let fixedFocus else { return }
        camera.setFocus(fixedFocus)
        addLog("Focus back to the fixed point")
    }

    func clearFixedFocus() {
        fixedFocus = nil
        fixedFocusZoom = nil
        addLog("Fixed focus cleared. Moves without a saved focus use the focus mode again.")
        applyFocusMode()
    }

    func clearFocus(for moveID: String) {
        guard let i = moves.firstIndex(where: { $0.id == moveID }) else { return }
        moves[i].focus = nil
        saveMoves()
        addLog(fixedFocus != nil ? "“\(moves[i].name)” is back to the fixed focus point" : "“\(moves[i].name)” is back to automatic focus on arrival")
    }

    /// The "Refocus" button and /focus route.
    func refocus() {
        guard let camera else { return }
        addLog("Refocusing")
        Task { await lockFocus(camera) }
    }

    // MARK: Moves

    enum Point { case start, end }

    /// Moves the camera to a move's end point (or its optional start point), the same way a preset does.
    func goTo(_ point: Point, of moveID: String) {
        guard let move = moves.first(where: { $0.id == moveID }) else { return }
        if point == .end {
            var plain = move
            plain.start = nil               // "Go" means: straight to the end point
            plain.trackAfterArriving = false
            plain.duration = min(move.duration, 4)
            play(plain, label: move.name, runningID: move.id)
        } else if let start = move.start {
            let toStart = Move(id: move.id, name: move.name, end: start, duration: 2, easing: .swift, focus: move.focus)
            play(toStart, label: "\(move.name) start", runningID: nil)
        }
    }

    func clearStart(for moveID: String) {
        guard let i = moves.firstIndex(where: { $0.id == moveID }) else { return }
        moves[i].start = nil
        saveMoves()
        addLog("“\(moves[i].name)” now starts from wherever the camera is")
    }

    func addMove() {
        let move = Move.blank(named: "New move \(moves.count + 1)")
        moves.append(move)
        selectedMoveID = move.id
        saveMoves()
        if camera != nil { captureEnd(for: move.id) }
    }

    func deleteMove(_ moveID: String) {
        moves.removeAll { $0.id == moveID }
        sceneMap.removeMove(moveID)
        saveSceneMap()
        thumbnails[moveID] = nil
        thumbnailStore.delete(for: moveID)
        if selectedMoveID == moveID { selectedMoveID = moves.first?.id }
        saveMoves()
    }

    /// Saves where the camera is now as the move's end point.
    func captureEnd(for moveID: String) {
        guard let camera else {
            addLog("Can't save the end point: camera not connected")
            return
        }
        Task {
            guard let i = moves.firstIndex(where: { $0.id == moveID }) else { return }
            guard let pose = await readPoseReliably(camera) else {
                addLog("Couldn't read the camera's position, so the end point for “\(moves[i].name)” was NOT saved. Try again.")
                return
            }
            moves[i].end = pose
            saveMoves()
            saveThumbnail(for: moveID)
            addLog("Saved end point for “\(moves[i].name)” (pan \(pose.pan), tilt \(pose.tilt), zoom \(pose.zoom))")
        }
    }

    private func readPoseReliably(_ camera: BirdDogCamera) async -> Pose? {
        for _ in 0..<5 {
            if let p = await camera.readPose() { return p }
        }
        return nil
    }

    // MARK: Preset pictures

    @Published private(set) var thumbnails: [String: CGImage] = [:]
    @Published var selectedMoveID: String?
    private let thumbnailStore = ThumbnailStore()

    private func saveThumbnail(for moveID: String) {
        guard let frame = video.snapshot(), let small = ThumbnailStore.scaled(frame, width: 480) else { return }
        thumbnails[moveID] = small
        thumbnailStore.save(small, for: moveID)
    }

    func loadThumbnails() {
        for move in moves {
            if let image = thumbnailStore.load(for: move.id) { thumbnails[move.id] = image }
        }
    }

    func captureStart(for moveID: String) {
        guard let camera else { return }
        Task {
            guard let pose = await readPoseReliably(camera), let i = moves.firstIndex(where: { $0.id == moveID }) else {
                addLog("Couldn't read the camera's position; start point not saved")
                return
            }
            moves[i].start = pose
            saveMoves()
            addLog("Saved start point for “\(moves[i].name)”")
        }
    }

    func saveMoves() {
        do { try store.save(moves) } catch { addLog("Couldn't save moves: \(error.localizedDescription)") }
    }

    // MARK: Camera power

    /// What Turn On goes to once the camera is awake. Defaults to the pulpit close shot.
    @Published var turnOnMoveID: String? = UserDefaults.standard.string(forKey: "turnOnMoveID") {
        didSet { UserDefaults.standard.set(turnOnMoveID, forKey: "turnOnMoveID") }
    }
    /// Shown while Turn On / Turn Off is working, e.g. "Waking camera…".
    @Published private(set) var powerStatus: String?
    private var powerTask: Task<Void, Never>?

    /// The saved choice, or the move whose name mentions the pulpit (preferring a "close" one).
    var resolvedTurnOnMove: Move? {
        if let id = turnOnMoveID, let m = moves.first(where: { $0.id == id }) { return m }
        let pulpit = moves.filter { $0.name.localizedCaseInsensitiveContains("pulpit") }
        return pulpit.first { $0.name.localizedCaseInsensitiveContains("close") } ?? pulpit.first
    }

    /// Wakes the camera, waits until it has finished starting up, then glides to the Turn On shot.
    func turnOn() {
        if camera == nil { connect() }
        guard let camera else {
            addLog("Can't turn on: enter the camera's IP address first")
            return
        }
        powerTask?.cancel()
        powerStatus = "Waking camera…"
        addLog("Turn On: sending power on")
        camera.setPower(true)
        let target = resolvedTurnOnMove
        powerTask = Task { [weak self] in
            // A camera coming out of standby takes a while and may run its own start-up pan/tilt check.
            let deadline = Date().addingTimeInterval(120)
            var ready = false
            var lastPose: Pose?
            var stableFor = 0
            while !Task.isCancelled, Date() < deadline {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard await camera.readPower() == true, let pose = await camera.readPose() else {
                    camera.setPower(true) // in case the first command arrived while it was still booting
                    continue
                }
                stableFor = (pose == lastPose) ? stableFor + 1 : 0
                lastPose = pose
                if stableFor >= 2 { ready = true; break } // stopped moving for 2 s: start-up is done
                await MainActor.run { self?.powerStatus = "Camera starting up…" }
            }
            guard let self, !Task.isCancelled else { return }
            self.connected = ready
            guard ready else {
                self.powerStatus = nil
                self.addLog("Turn On: the camera didn't report ready within 2 minutes")
                return
            }
            self.addLog("Camera is on")
            self.powerStatus = nil
            if let target, let engine = self.engine {
                // Full speed, no easing: Turn On ignores the move's own time and curve.
                self.addLog("Going to “\(target.name)” at full speed")
                let outcome = await engine.rush(to: target.end)
                self.addLog(outcome == .arrived ? "Ready: \(target.name)" : "Turn On: didn't quite reach “\(target.name)”")
                if let f = target.focus ?? self.fixedFocus(forZoom: target.end.zoom), let camera = self.camera {
                    camera.setFocus(f)
                } else if self.focusMode != .manual, let camera = self.camera { await self.lockFocus(camera) }
            } else {
                self.addLog("Turn On: no Turn On shot chosen, so the camera stays where it started")
            }
            if !self.video.hasVideo { self.video.findAndConnect(cameraHost: self.cameraHost) }
        }
    }

    /// Parks the camera (lens all the way down, zoomed all the way out, to keep dust off), then powers it off.
    func turnOff() {
        guard let camera, let engine else {
            addLog("Can't turn off: camera not connected")
            return
        }
        powerTask?.cancel()
        moveTask?.cancel()
        runningMoveID = nil
        powerStatus = "Parking camera…"
        addLog("Turn Off: tilting down and zooming out")
        powerTask = Task { [weak self] in
            await self?.stopTracking(easeOut: false)
            let parked = await engine.park()
            guard let self, !Task.isCancelled else { return }
            if let parked { self.addLog("Parked at tilt \(parked.tilt), zoom \(parked.zoom)") }
            camera.setPower(false)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let on = await camera.readPower()
            self.powerStatus = nil
            self.connected = false
            self.addLog(on == false ? "Camera is off (standby)" : "Sent power off")
        }
    }

    // MARK: AI tracking

    func setTracking(_ on: Bool) {
        if on { startTracking() } else {
            Task {
                await stopTracking(easeOut: true)
                // Back to a still shot: focus once and hold, like after a move (or back to the fixed point).
                guard runningMoveID == nil, let camera else { return }
                let zoom = await camera.readPose()?.zoom
                if let f = self.fixedFocus(forZoom: zoom) { camera.setFocus(f) } else if focusMode != .manual { await lockFocus(camera) }
            }
        }
    }

    func startTracking(keepFocus: Bool = false) {
        guard let camera else {
            addLog("Can't track: camera not connected")
            return
        }
        guard case .receiving = video.status else {
            addLog("Can't track: no NDI preview (tracking needs the video)")
            return
        }
        if runningMoveID != nil {
            moveTask?.cancel()
            runningMoveID = nil
        }
        trackingTask?.cancel()
        tracker.reset()
        stoppingTracking = false
        trackingEnabled = true
        video.analyse = true
        // A moving subject needs continuous focus, unless this shot has its own saved focus point.
        if focusMode != .manual, !keepFocus { camera.setAutoFocus(true) }
        addLog("AI tracking on")
        trackingTask = Task { [weak self] in
            let interval = 1.0 / 20
            var tick = 0
            let started = Date()
            while !Task.isCancelled {
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                // While stopping, pretend the subject is gone so speed eases down to zero.
                let cmd = self.tracker.command(at: self.stoppingTracking ? .greatestFiniteMagnitude : now,
                                               dt: interval, zoom: self.lastZoom)
                camera.drive(panSpeed: cmd.panStep, tiltSpeed: cmd.tiltStep, zoomSpeed: 0)
                self.trackedBox = self.stoppingTracking ? nil : self.tracker.subject
                if self.stoppingTracking && self.tracker.isAtRest { break }
                tick += 1
                if tick % 20 == 0 { // refresh zoom about once a second, for zoom-aware speed
                    Task { if let z = await camera.readPose()?.zoom { self.lastZoom = z } }
                }
                let wait = started.addingTimeInterval(Double(tick) * interval).timeIntervalSinceNow
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            }
            camera.stopAll()
        }
    }

    /// Stops following. With `easeOut`, the camera glides to a stop instead of halting.
    func stopTracking(easeOut: Bool) async {
        guard trackingEnabled || trackingTask != nil else { return }
        trackingEnabled = false
        video.analyse = false
        trackedBox = nil
        if easeOut, let task = trackingTask {
            stoppingTracking = true
            await task.value
        } else {
            trackingTask?.cancel()
            camera?.stopAll()
        }
        trackingTask = nil
        stoppingTracking = false
        addLog("AI tracking off")
    }

    private func observe(_ detections: [Detection]) {
        guard trackingEnabled, !stoppingTracking else { return }
        tracker.observe(detections, at: ProcessInfo.processInfo.systemUptime)
        trackedBox = tracker.subject
    }

    /// Click on a person in the preview to follow them instead (normalized point, origin top-left).
    func chooseSubject(at point: CGPoint) {
        tracker.choose(near: point, from: video.detections, at: ProcessInfo.processInfo.systemUptime)
        trackedBox = tracker.subject
    }

    // MARK: Ecamm + Stream Deck

    /// Switch Ecamm to `scene` and run the move mapped to it, at the same time.
    func trigger(scene: String) {
        // Ecamm will report this switch a moment later; the move is starting here, so don't start it twice.
        ecamm.willSwitch(to: scene)
        if let err = EcammBridge.switchScene(named: scene) {
            addLog("Ecamm didn't switch to “\(scene)”: \(err)")
        } else {
            addLog("Ecamm scene → \(scene)")
            activeScene = scene
            if !knownScenes.contains(where: { $0.caseInsensitiveCompare(scene) == .orderedSame }) {
                knownScenes.append(scene)
                UserDefaults.standard.set(knownScenes, forKey: "knownScenes")
            }
        }
        if let id = sceneMap.moveID(forScene: scene) {
            run(moveID: id)
        }
    }

    /// The shot an Ecamm scene uses, if any.
    func move(for scene: EcammScene) -> Move? {
        sceneMap.moveID(for: scene).flatMap { id in moves.first { $0.id == id } }
    }

    /// Points an Ecamm scene at a shot (nil: the scene doesn't move the camera).
    func setShot(_ moveID: String?, for scene: EcammScene) {
        sceneMap.set(moveID, for: scene)
        saveSceneMap()
    }

    /// Same, for a scene PTZ Flow knows only by name (Ecamm isn't connected right now).
    func setShot(_ moveID: String?, forSceneNamed name: String) {
        sceneMap.set(moveID, scene: name)
        saveSceneMap()
    }

    /// The Ecamm scenes that use a shot.
    func scenes(using moveID: String) -> [String] {
        sceneMap.scenes(using: moveID)
    }

    /// Loads the scene map. The first time, it's built from the scene name each move used to carry (before
    /// 0.15.0 a move named its one scene); those names are then cleared so there's a single place to edit.
    private func loadSceneMap() {
        if let data = UserDefaults.standard.data(forKey: "sceneMap"),
           let map = try? JSONDecoder().decode(SceneMap.self, from: data) {
            sceneMap = map
            return
        }
        sceneMap = SceneMap.migrating(from: moves)
        saveSceneMap()
        if moves.contains(where: { $0.ecammScene != nil }) {
            for i in moves.indices { moves[i].ecammScene = nil }
            saveMoves()
        }
    }

    private func saveSceneMap() {
        if let data = try? JSONEncoder().encode(sceneMap) { UserDefaults.standard.set(data, forKey: "sceneMap") }
    }

    /// Ecamm reported a scene. Only a change made in Ecamm itself (not PTZ Flow's own switch, and not the
    /// scene that was already live when PTZ Flow or Ecamm opened) moves the camera.
    private func ecammWentTo(_ scene: EcammScene, _ decision: SceneFollower.Decision) {
        activeScene = scene.name
        guard decision == .changed else { return }
        guard let move = move(for: scene) else {
            addLog("Ecamm scene → \(scene.name) (no move set for it)")
            return
        }
        addLog("Ecamm scene → \(scene.name), running “\(move.name)”")
        run(moveID: move.id)
    }

    private func startServer() {
        let server = ControlServer { [weak self] route in
            await self?.handle(route: route) ?? .json(404, #"{"error":"not ready"}"#)
        }
        do {
            try server.start()
            self.server = server
        } catch {
            serverError = "Stream Deck link couldn't start on port \(ControlServer.defaultPort): \(error.localizedDescription)"
        }
    }

    private func handle(route: [String]) -> ControlResponse {
        switch (route.first, route.count) {
        case ("scene", 2):
            trigger(scene: route[1])
            return .json(200, #"{"ok":true}"#)
        case ("power", 2):
            switch route[1].lowercased() {
            case "on": turnOn()
            case "off": turnOff()
            default: return .json(404, #"{"error":"use /power/on or /power/off"}"#)
            }
            return .json(200, #"{"ok":true}"#)
        case ("preset", 2):
            guard let n = Int(route[1]), n >= 1, n <= min(4, moves.count) else { return .json(404, #"{"error":"use /preset/1 to /preset/4"}"#) }
            recallPreset(n)
            return .json(200, #"{"ok":true}"#)
        case ("move", 2):
            guard moves.contains(where: { $0.id == route[1] }) else { return .json(404, #"{"error":"unknown move"}"#) }
            run(moveID: route[1])
            return .json(200, #"{"ok":true}"#)
        case ("track", 2):
            switch route[1].lowercased() {
            case "on": startTracking()
            case "off": setTracking(false)
            case "toggle": setTracking(!trackingEnabled)
            default: return .json(404, #"{"error":"use /track/on, /track/off or /track/toggle"}"#)
            }
            return .json(200, "{\"tracking\":\(trackingEnabled)}")
        case ("focus", 1):
            refocus()
            return .json(200, #"{"ok":true}"#)
        case ("focus", 3) where route[1].lowercased() == "save":
            guard moves.contains(where: { $0.id == route[2] }) else { return .json(404, #"{"error":"unknown move"}"#) }
            captureFocus(for: route[2])
            return .json(200, #"{"ok":true}"#)
        case ("focus", 2) where route[1].lowercased() == "fixed":
            guard fixedFocus != nil else { return .json(404, #"{"error":"no fixed focus point set"}"#) }
            goToFixedFocus()
            return .json(200, #"{"ok":true}"#)
        case ("stop", 1):
            stop()
            return .json(200, #"{"ok":true}"#)
        case ("state", 1):
            return .json(remoteState)
        case ("thumbnail", 2):
            guard let data = thumbnailStore.data(for: route[1]) else { return .json(404, #"{"error":"no picture"}"#) }
            return ControlResponse(status: 200, body: data, contentType: "image/jpeg")
        case ("jog", _):
            guard let jog = RemoteJog.parse(route) else { return .json(404, #"{"error":"use /jog/<pan>/<tilt>/<zoom>, each -1 to 1, or /jog/stop"}"#) }
            remoteJog(jog)
            return .json(200, #"{"ok":true}"#)
        case ("motiontest", 1):
            // Same as the Settings button (lets the motion test be run from a script).
            runMotionTest()
            return .json(200, #"{"ok":true}"#)
        case ("speedmap", 1):
            // The learned and measured speeds, for checking the motion from a script.
            guard let engine, let data = try? JSONEncoder().encode(engine.speedMap) else { return .json(404, #"{"error":"not connected"}"#) }
            return ControlResponse(status: 200, body: data, contentType: "application/json")
        case ("status", 1):
            return .json(200, "{\"connected\":\(connected),\"running\":\(runningMoveID.map { "\"\($0)\"" } ?? "null"),\"tracking\":\(trackingEnabled),\"motionTest\":\(motionTestRunning),\"version\":\"\(AppVersion.running)\"}")
        default:
            return .json(404, #"{"error":"unknown route"}"#)
        }
    }

    /// Everything the Stream Deck plugin shows: see `RemoteState`.
    var remoteState: RemoteState {
        RemoteState(
            version: AppVersion.running, connected: connected, running: runningMoveID, progress: progress,
            lastMove: lastMoveID, scene: activeScene, tracking: trackingEnabled, power: powerStatus,
            focusMode: focusMode.rawValue,
            scenes: RemoteState.sceneNames([], extra: ecamm.scenes.map(\.name) + sceneMap.links.map(\.scene) + knownScenes),
            moves: RemoteState.moveInfos(moves, scene: { self.sceneMap.scenes(using: $0).first }) { thumbnails[$0] != nil },
            sceneShots: Dictionary(sceneMap.links.map { ($0.scene, $0.moveID) }, uniquingKeysWith: { first, _ in first }))
    }

    private var remoteJogTimeout: Task<Void, Never>?

    /// A Stream Deck dial is turning. Drives the camera like the joystick, and stops it if the
    /// dial goes quiet for `RemoteJog.deadman` seconds (or the plugin goes away mid-turn).
    func remoteJog(_ jog: RemoteJog) {
        remoteJogTimeout?.cancel()
        guard !jog.isStill else {
            releaseJog()
            return
        }
        self.jog(x: jog.pan, y: -jog.tilt, zoom: jog.zoom)
        remoteJogTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(RemoteJog.deadman * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.releaseJog()
        }
    }

    // MARK: Updates

    func checkForUpdates() async {
        if let release = await updateChecker.availableUpdate(currentVersion: AppVersion.running) {
            if release != availableUpdate { updateDismissed = false }
            availableUpdate = release
        }
    }

    /// Never nag during a recording.
    var showUpdateBanner: Bool {
        availableUpdate != nil && !updateDismissed && !isRecording
    }

    // MARK: Log

    func addLog(_ text: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        log.insert("\(time)  \(text)", at: 0)
        if log.count > 50 { log.removeLast() }
    }
}

/// Lets exactly one caller through, from any thread (used to send a saved focus once per move).
final class FocusLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}
