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
}

public extension PTZCamera {
    var latencyEstimate: Double { 0 }
    func readFocus() async -> Int? { nil }
    func setFocus(_ position: Int) {}
    func driveFocus(_ speed: Int) {}
    func storePreset(_ slot: Int) {}
    func moveAbsolute(to pose: Pose, panSpeed: Int, tiltSpeed: Int) { moveAbsolute(to: pose, speed: max(panSpeed, tiltSpeed)) }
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
    /// The BirdDog answers a zoom position inquiry with the TARGET of an absolute zoom (zoom direct) as soon as
    /// it starts, while the lens takes seconds to get there, and keeps reporting it even after a zoom stop. Any
    /// zoom drive command makes it report the lens again (found on Nathan's X1 Ultra, 2026-12-09). So while a
    /// zoom direct runs, a reading equal to its target is replaced by an estimate, and once it should be done
    /// (or was stopped) one tiny zoom drive refreshes the reading before it is trusted.
    private var lastRealZoom: Int?
    private var zoomDirect: (from: Int, to: Int, sent: Date, until: Date)?
    private var zoomNeedsRefresh = false
    /// Rough speed of a zoom direct, for the estimate (units/s). Erring slow only delays the refresh.
    static let zoomDirectSpeed = 2500.0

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
            if abs(z - d.to) <= 8 && now < d.until {
                // Still under way: the reading is just the target. Estimate where the lens is.
                let f = min(max(now.timeIntervalSince(d.sent) / max(d.until.timeIntervalSince(d.sent), 0.01), 0), 1)
                z = d.from + Int((Double(d.to - d.from) * f).rounded())
                lock.unlock()
                return Pose(pan: pt.pan, tilt: pt.tilt, zoom: z)
            }
            zoomDirect = nil
            if abs(z - d.to) <= 8 { zoomNeedsRefresh = true } // should be there by now; confirm with the lens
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

    /// A 35 ms zoom drive at speed 0, then a stop: makes the camera report the lens again after a zoom direct.
    private func refreshZoomReading() async {
        client.command([0x81, 0x01, 0x04, 0x07, 0x20, 0xFF])
        try? await Task.sleep(nanoseconds: 35_000_000)
        client.command(VISCA.zoomStop)
        lock.lock(); lastZoomSpeed = 0; lock.unlock()
        try? await Task.sleep(nanoseconds: 30_000_000)
    }

    /// Called (under `lock`) whenever a zoom direct is sent.
    private func startZoomDirect(to target: Int) {
        let now = Date()
        let from = lastRealZoom ?? target
        let d = Double(abs(target - from))
        zoomDirect = (from, target, now, now.addingTimeInterval(d / Self.zoomDirectSpeed + 0.4))
    }

    /// Called (under `lock`) when a zoom command replaces a running zoom direct.
    private func endZoomDirect(byDrive: Bool) {
        guard zoomDirect != nil else { return }
        zoomDirect = nil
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

    public func readFocus() async -> Int? {
        await inquiries.acquire()
        defer { Task { await inquiries.release() } }
        guard let reply = await client.inquire(VISCA.focusPositionInquiry, replyLength: 7) else { return nil }
        return VISCA.parseFocus(reply)
    }

    public func setFocus(_ position: Int) {
        client.command(VISCA.focusMode(auto: false))
        client.command(VISCA.focusDirect(position))
    }

    public func moveAbsolute(to pose: Pose, panSpeed: Int, tiltSpeed: Int) {
        lock.lock(); defer { lock.unlock() }
        lastPanTilt = (Int.min, Int.min)
        client.command(VISCA.absolutePanTilt(pan: pose.pan, tilt: pose.tilt, panSpeed: panSpeed, tiltSpeed: tiltSpeed))
        client.command(VISCA.zoomDirect(pose.zoom))
        startZoomDirect(to: pose.zoom)
        lastZoomSpeed = Int.min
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
