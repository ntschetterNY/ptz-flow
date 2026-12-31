import Foundation

/// What the motion engine needs from a camera. Speeds are signed: positive pan = right,
/// positive tilt = up, positive zoom = tele. (Directions are a guess until checked on the camera.)
public protocol PTZCamera: AnyObject, Sendable {
    func readPose() async -> Pose?
    func drive(panSpeed: Int, tiltSpeed: Int, zoomSpeed: Int)
    func stopAll()
    func setAutoFocus(_ on: Bool)
    func onePushFocus()
    /// Exact landing: the camera's own absolute position move, at a slow speed (1...24).
    func moveAbsolute(to pose: Pose, speed: Int)
    func setPower(_ on: Bool)
    /// true = on, false = standby, nil = no answer.
    func readPower() async -> Bool?
    /// Round-trip time to the camera in seconds (0 if unknown). Larger over a VPN.
    var latencyEstimate: Double { get }
    /// The lens focus position, or nil if the camera didn't answer.
    func readFocus() async -> Int?
    /// Puts the camera in manual focus and drives the lens to an exact focus position.
    func setFocus(_ position: Int)
    /// Turns the focus ring: positive = farther, negative = nearer, 0 = stop (speed 0...7).
    func driveFocus(_ speed: Int)
    /// Stores where the camera is now (position, zoom and focus) in the camera's own preset slot (0-based).
    func storePreset(_ slot: Int)
    /// The camera's own absolute move with separate pan and tilt speeds (pan 1...24, tilt 1...21).
    func moveAbsolute(to pose: Pose, panSpeed: Int, tiltSpeed: Int)
    /// The zoom alone straight to an exact position (the camera's own zoom direct).
    func zoomTo(_ zoom: Int)
    /// Seconds until a running zoom direct should be done (0 if none).
    var zoomBusy: Double { get }
    /// Sends the lens to a focus position right now, without waiting for anything, if the camera will take a
    /// focus position at this moment. Returns false (and sends nothing) when it won't.
    @discardableResult func pullFocus(_ position: Int) -> Bool
    /// The target of the zoom direct the lens is resting on (or still travelling to); nil once the zoom has been
    /// driven since.
    var zoomHeldAt: Int? { get }
    /// Makes the camera take focus positions again after a zoom direct (and report the real zoom). The lens
    /// moves a little and the picture blurs for a moment, so it is for putting a missed focus right, not for
    /// every landing.
    func releaseZoomHold() async
}

public extension PTZCamera {
    var latencyEstimate: Double { 0 }
    func readFocus() async -> Int? { nil }
    func setFocus(_ position: Int) {}
    func driveFocus(_ speed: Int) {}
    func storePreset(_ slot: Int) {}
    func moveAbsolute(to pose: Pose, panSpeed: Int, tiltSpeed: Int) { moveAbsolute(to: pose, speed: max(panSpeed, tiltSpeed)) }
    func zoomTo(_ zoom: Int) {}
    var zoomBusy: Double { 0 }
    @discardableResult func pullFocus(_ position: Int) -> Bool { setFocus(position); return true }
    var zoomHeldAt: Int? { nil }
    func releaseZoomHold() async {}
}

/// A BirdDog PTZ camera controlled over VISCA-over-IP.
public final class BirdDogCamera: PTZCamera, @unchecked Sendable {
    public let host: String
    private let client: VISCAClient
    private var lastZoomSpeed = Int.min
    private var lastPanTilt = (Int.min, Int.min)
    private var lastPanTiltSent = Date.distantPast
    private let lock = NSLock()
    private let inquiries = AsyncMutex()
    /// The BirdDog answers a zoom position inquiry with (about) the TARGET of an absolute zoom (zoom direct) as
    /// soon as it starts, while the lens takes a while to get there, and keeps reporting it even after a zoom
    /// stop. Any zoom drive command makes it report the lens again (found on Nathan's X1 Ultra, 2026-12-09). So
    /// while a zoom direct runs the reading is replaced by an estimate, and once it has arrived the lens is
    /// reported as being on that target until the zoom is next driven.
    ///
    /// Until 0.15.10 a tiny tele/wide drive pair was sent after every zoom direct to make the reading real (and
    /// to let focus direct work again). Measured from the picture on 12-31: that pair blurs the shot for almost a
    /// second, and near tele it leaves the zoom about 30 units from where the zoom direct put it, which is enough
    /// to take a saved focus out of its sharp window. It is now sent only when a zoom direct was stopped halfway
    /// (the lens is then somewhere unknown) or when a focus position has to be forced (`setFocus`).
    private var lastRealZoom: Int?
    private var zoomDirect: (from: Int, to: Int, sent: Date, until: Date)?
    private var zoomNeedsRefresh = false
    /// After a zoom direct the BirdDog silently IGNORES focus direct (it acks and completes, the lens doesn't
    /// move) until a zoom drive command is sent; zoom stop, the speed-0 extended drive, a focus stop and an
    /// auto/manual toggle don't clear it (found on Nathan's X1 Ultra, 2026-12-13, by measuring the picture's
    /// sharpness over NDI). Every landing ends with a zoom direct, so the arrival focus never took.
    /// It starts out true: the app can't know what the camera did before it connected, and since 0.15.10 every
    /// landing leaves the camera in this state. (A focus position sent on that wrong assumption was dropped
    /// by the camera, and the app took where the focus then sat as the camera's doing.)
    private var focusDirectBlocked = true
    /// The last time a zoom direct was still travelling, so a focus can wait for it (focus follows the zoom).
    private var zoomDirectBusyUntil = Date.distantPast
    private let focusQueue = DispatchQueue(label: "ptzflow.focus")

    public init(host: String, port: UInt16 = VISCA.defaultPort) {
        self.host = host
        client = VISCAClient(host: host, port: port)
        client.start()
    }

    deinit {
        client.stop()
    }

    public func readPose() async -> Pose? {
        // One position query at a time: the move loop, tracking and "Set A/B" may all ask.
        await inquiries.acquire()
        defer { Task { await inquiries.release() } }
        // Both asked at once (0.15.2): one round trip per reading instead of two.
        async let ptAsk = client.inquire(VISCA.panTiltPositionInquiry, replyLength: 11)
        async let zAsk = client.inquire(VISCA.zoomPositionInquiry, replyLength: 7)
        let (ptReply, zReply) = await (ptAsk, zAsk)
        guard let ptReply, let pt = VISCA.parsePanTilt(ptReply), let zReply, var z = VISCA.parseZoom(zReply) else {
            return nil
        }
        lock.lock()
        if let d = zoomDirect {
            let now = Date()
            if now < d.until {
                // Still under way: the reading is just the target. Estimate where the lens is.
                let f = min(max(now.timeIntervalSince(d.sent) / max(d.until.timeIntervalSince(d.sent), 0.01), 0), 1)
                z = d.from + Int((Double(d.to - d.from) * f).rounded())
            } else {
                // Arrived: the lens rests where this target always puts it. (The camera's own answer stays a
                // stale number near the target, e.g. 9258 or 9269 for 9269, until the zoom is driven.)
                z = d.to
                lastRealZoom = z
            }
            lock.unlock()
            return Pose(pan: pt.pan, tilt: pt.tilt, zoom: z)
        }
        let refresh = zoomNeedsRefresh
        zoomNeedsRefresh = false
        if !refresh { lastRealZoom = z }
        lock.unlock()
        guard refresh else { return Pose(pan: pt.pan, tilt: pt.tilt, zoom: z) }
        await refreshZoomReading()
        guard let again = await client.inquire(VISCA.zoomPositionInquiry, replyLength: 7), let real = VISCA.parseZoom(again) else {
            return Pose(pan: pt.pan, tilt: pt.tilt, zoom: z)
        }
        lock.lock(); lastRealZoom = real; lock.unlock()
        return Pose(pan: pt.pan, tilt: pt.tilt, zoom: real)
    }

    /// Makes the camera report the lens again after a zoom direct that was stopped halfway.
    /// 0.15.7 sent a 35 ms tele drive here: on the camera that zoomed in about 140 units every time (and the
    /// focus followed), which showed as a small zoom bump after every landing. An instant tele-then-stop and
    /// wide-then-stop pair nets about nothing, but it is not invisible (see `zoomDirect`).
    private func refreshZoomReading() async {
        // Never while a zoom direct may still be running: the drive pair stops it where it is. On 12-13 a landing
        // correction of ~200 units was cut off this way, so the zoom stopped short and the saved focus was soft.
        let wait = zoomBusy
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        sendZoomNudgePair()
        lock.lock(); lastZoomSpeed = 0; lock.unlock()
        // The answer stays stale for about 0.6 s after the pair (measured 12-31).
        try? await Task.sleep(nanoseconds: 750_000_000)
    }

    /// Tele at the slowest speed and stop at once, then the same wide: a zoom drive that leaves the lens where it
    /// was. Clears the zoom-direct state (stale readings, ignored focus direct).
    private func sendZoomNudgePair() {
        client.command([0x81, 0x01, 0x04, 0x07, 0x20, 0xFF])
        client.command(VISCA.zoomStop)
        client.command([0x81, 0x01, 0x04, 0x07, 0x30, 0xFF])
        client.command(VISCA.zoomStop)
        lock.lock()
        // The readings are real again too: no second refresh needed.
        focusDirectBlocked = false; lastZoomSpeed = 0; zoomDirect = nil; zoomNeedsRefresh = false
        lock.unlock()
    }

    /// Called (under `lock`) whenever a zoom direct is sent.
    private func startZoomDirect(to target: Int) {
        let now = Date()
        let from = lastRealZoom ?? target
        let d = Double(abs(target - from))
        focusDirectBlocked = true
        // Measured 12-13 from the picture: a zoom direct starts about 0.15 s after it's sent and runs about
        // 3,400 units/s.
        // The start point can be a stale reading, so never assume it is over in under 0.8 s.
        zoomDirectBusyUntil = now.addingTimeInterval(max(d / 3000 + 0.45, 0.8))
        zoomDirect = (from, target, now, zoomDirectBusyUntil)
    }

    /// Called (under `lock`) when a zoom command replaces a running zoom direct.
    private func endZoomDirect(byDrive: Bool) {
        guard let d = zoomDirect else { return }
        // A stop after it has arrived changes nothing: the lens still rests on that target (and the camera still
        // ignores focus direct and answers with the stale zoom).
        if !byDrive, Date() >= d.until { return }
        zoomDirect = nil
        zoomDirectBusyUntil = .distantPast
        // A moving zoom drive already makes the readings real; a stop leaves them stuck at the target.
        zoomNeedsRefresh = !byDrive
    }

    public func drive(panSpeed: Int, tiltSpeed: Int, zoomSpeed: Int) {
        lock.lock(); defer { lock.unlock() }
        // Don't flood the camera with identical speed commands; resend now and then in case a UDP packet was lost.
        let now = Date()
        if (panSpeed, tiltSpeed) == lastPanTilt, now.timeIntervalSince(lastPanTiltSent) < 0.5 {
            sendZoomIfChanged(zoomSpeed)
            return
        }
        lastPanTilt = (panSpeed, tiltSpeed)
        lastPanTiltSent = now
        let panDir: VISCA.PanDirection = panSpeed > 0 ? .right : (panSpeed < 0 ? .left : .stop)
        let tiltDir: VISCA.TiltDirection = tiltSpeed > 0 ? .up : (tiltSpeed < 0 ? .down : .stop)
        client.command(VISCA.panTiltDriveExtended(panSpeed: abs(panSpeed), tiltSpeed: abs(tiltSpeed), pan: panDir, tilt: tiltDir))
        sendZoomIfChanged(zoomSpeed)
    }

    private func sendZoomIfChanged(_ zoomSpeed: Int) {
        if zoomSpeed != lastZoomSpeed {
            endZoomDirect(byDrive: zoomSpeed != 0)
            if zoomSpeed != 0 { focusDirectBlocked = false; zoomDirectBusyUntil = .distantPast }
            client.command(VISCA.zoomVariableExtended(speed: zoomSpeed))
            lastZoomSpeed = zoomSpeed
        }
    }

    public func stopAll() {
        lock.lock(); defer { lock.unlock() }
        client.command(VISCA.panTiltStop)
        client.command(VISCA.zoomStop)
        endZoomDirect(byDrive: false)
        lastZoomSpeed = 0
        lastPanTilt = (0, 0)
        lastPanTiltSent = Date()
    }

    public var latencyEstimate: Double { client.roundTripTime }

    public func setPower(_ on: Bool) {
        client.command(VISCA.power(on: on))
    }

    public func readPower() async -> Bool? {
        await inquiries.acquire()
        defer { Task { await inquiries.release() } }
        guard let reply = await client.inquire(VISCA.powerInquiry, replyLength: 4) else { return nil }
        return VISCA.parsePower(reply)
    }

    public func setAutoFocus(_ on: Bool) {
        client.command(VISCA.focusMode(auto: on))
    }

    public func onePushFocus() {
        client.command(VISCA.onePushAutoFocus)
    }

    /// The lens's real focus. The camera answers a focus inquiry with the last focus-direct TARGET (even after a
    /// One Push has moved the lens, or after the zoom has dragged the focus along) until a focus drive command is
    /// sent, so a focus stop goes first. (0.15.7 saved that stale number as a scene's focus.) Don't call it while
    /// a One Push or a focus direct is still running: the stop would end it.
    public func readFocus() async -> Int? {
        await inquiries.acquire()
        defer { Task { await inquiries.release() } }
        client.command(VISCA.focusDrive(speed: 0))
        try? await Task.sleep(nanoseconds: 80_000_000)
        guard let reply = await client.inquire(VISCA.focusPositionInquiry, replyLength: 7) else { return nil }
        return VISCA.parseFocus(reply)
    }

    /// Manual focus at an exact lens position. In manual focus the BirdDog moves the focus along with the zoom,
    /// so a focus sent while a zoom direct is still travelling would be dragged off: it waits for the zoom
    /// first, then clears the camera's after-zoom-direct block on focus direct (with the tele/wide drive pair,
    /// which shows as a moment of blur: a move's own focus goes through `pullFocus` instead).
    public func setFocus(_ position: Int) {
        lock.lock()
        let wait = max(zoomDirectBusyUntil.timeIntervalSinceNow, 0)
        lock.unlock()
        focusQueue.asyncAfter(deadline: .now() + wait) { [self] in
            lock.lock()
            let blocked = focusDirectBlocked
            lock.unlock()
            if blocked {
                sendZoomNudgePair()
                Thread.sleep(forTimeInterval: 0.15)
            }
            client.command(VISCA.focusMode(auto: false))
            client.command(VISCA.focusDirect(position))
        }
    }

    public var zoomBusy: Double { focusDelay }

    public var zoomHeldAt: Int? {
        lock.lock(); defer { lock.unlock() }
        return zoomDirect?.to
    }

    public func releaseZoomHold() async {
        await inquiries.acquire()
        defer { Task { await inquiries.release() } }
        await refreshZoomReading()
        lock.lock(); zoomNeedsRefresh = false; lock.unlock()
    }

    /// The focus position sent straight away. Used at the end of a move, just before the zoom direct that finishes
    /// the zoom: sent in that order the camera takes both, and carries the focus along with the last of the zoom
    /// (measured 12-31). After a zoom direct it would be ignored, so nothing is sent then.
    @discardableResult
    public func pullFocus(_ position: Int) -> Bool {
        lock.lock()
        let blocked = focusDirectBlocked
        lock.unlock()
        guard !blocked else { return false }
        client.command(VISCA.focusMode(auto: false))
        client.command(VISCA.focusDirect(position & 0xFFFF))
        return true
    }

    /// How long a focus sent now would wait for a zoom direct to finish (0 if none is running).
    public var focusDelay: Double {
        lock.lock(); defer { lock.unlock() }
        return max(zoomDirectBusyUntil.timeIntervalSinceNow, 0)
    }

    public func moveAbsolute(to pose: Pose, panSpeed: Int, tiltSpeed: Int) {
        lock.lock(); defer { lock.unlock() }
        lastPanTilt = (Int.min, Int.min)
        client.command(VISCA.absolutePanTilt(pan: pose.pan, tilt: pose.tilt, panSpeed: panSpeed, tiltSpeed: tiltSpeed))
        client.command(VISCA.zoomDirect(pose.zoom))
        startZoomDirect(to: pose.zoom)
        lastZoomSpeed = Int.min
    }

    public func zoomTo(_ zoom: Int) {
        lock.lock(); defer { lock.unlock() }
        client.command(VISCA.zoomDirect(zoom))
        startZoomDirect(to: zoom)
        // As if stopped: pan/tilt drives that follow send no zoom command, which would cut the zoom direct short.
        lastZoomSpeed = 0
    }

    public func storePreset(_ slot: Int) {
        client.command(VISCA.presetSet(slot))
    }

    public func driveFocus(_ speed: Int) {
        if speed != 0 { client.command(VISCA.focusMode(auto: false)) }
        client.command(VISCA.focusDrive(speed: speed))
    }

    /// The camera's own absolute move: it servos to the exact position. Speed 1 (slowest) ... 24.
    public func moveAbsolute(to pose: Pose, speed: Int) {
        lock.lock(); defer { lock.unlock() }
        lastPanTilt = (Int.min, Int.min) // next drive() must be sent
        client.command(VISCA.absolutePanTilt(pan: pose.pan, tilt: pose.tilt, panSpeed: speed, tiltSpeed: min(speed, 21)))
        client.command(VISCA.zoomDirect(pose.zoom))
        startZoomDirect(to: pose.zoom)
        lastZoomSpeed = Int.min
    }
}

/// Lets async callers take turns.
actor AsyncMutex {
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { queue.append($0) }
    }

    func release() {
        if queue.isEmpty {
            busy = false
        } else {
            queue.removeFirst().resume()
        }
    }
}
