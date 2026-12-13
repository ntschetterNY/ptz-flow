import Foundation
import Network

/// A UDP VISCA-over-IP connection to one camera.
public final class VISCAClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "ptzflow.visca")
    private var sequence: UInt32 = 0
    private var rtt: Double = 0.03
    /// Smoothed time for an inquiry to come back (seconds). Over a VPN this is often 50-200 ms.
    public var roundTripTime: Double { queue.sync { rtt } }
    /// The pending inquiries, oldest first: the reply length each expects, its sequence number, and who to hand
    /// the reply to. Several can be in flight (0.15.2: pan/tilt and zoom are asked together, which halves the
    /// time between position readings).
    private var waiters: [(length: Int, sequence: UInt32, deliver: ([UInt8]) -> Void)] = []
    /// Set once the camera has answered an inquiry with that inquiry's own sequence number. From then on a
    /// reply carrying any other number is a late answer to an earlier inquiry and is thrown away. (Until then
    /// replies are matched by length only, so a camera that doesn't echo the number still works.)
    private var echoesSequence = false

    public init(host: String, port: UInt16 = VISCA.defaultPort) {
        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? 52381,
            using: .udp
        )
    }

    public func start() {
        connection.start(queue: queue)
        receiveLoop()
        queue.async { self.sendRaw(VISCA.resetSequencePacket) }
    }

    public func stop() {
        connection.cancel()
    }

    /// Fire-and-forget command.
    public func command(_ payload: [UInt8]) {
        queue.async {
            self.sequence &+= 1
            self.sendRaw(VISCA.packet(.command, payload: payload, sequence: self.sequence))
        }
    }

    /// Sends an inquiry and waits for its `90 50 ...` reply, or nil after `timeout` seconds.
    /// `replyLength` filters out a late reply to an earlier inquiry (e.g. a zoom reply arriving while we wait
    /// for pan/tilt), which used to make a position read fail and a move give up.
    public func inquire(_ payload: [UInt8], replyLength: Int? = nil, timeout: TimeInterval? = nil) async -> [UInt8]? {
        await withCheckedContinuation { (continuation: CheckedContinuation<[UInt8]?, Never>) in
            queue.async {
                let once = Once()
                let sent = Date()
                // Wait long enough for a slow (VPN) link, based on how long replies have been taking.
                let wait = timeout ?? min(max(0.25, self.rtt * 3 + 0.05), 1.5)
                let finish: ([UInt8]?) -> Void = { reply in
                    guard !once.done else { return }
                    once.done = true
                    if reply != nil { self.rtt = self.rtt * 0.8 + Date().timeIntervalSince(sent) * 0.2 }
                    continuation.resume(returning: reply)
                }
                self.sequence &+= 1
                let mine = self.sequence
                self.waiters.append((replyLength ?? 0, mine, { finish($0) }))
                self.sendRaw(VISCA.packet(.inquiry, payload: payload, sequence: mine))
                self.queue.asyncAfter(deadline: .now() + wait) {
                    if !once.done {
                        self.waiters.removeAll { $0.sequence == mine }
                        finish(nil)
                    }
                }
            }
        }
    }

    private func sendRaw(_ bytes: [UInt8]) {
        connection.send(content: Data(bytes), completion: .contentProcessed { _ in })
        if let log = Self.trafficLog { log.write(bytes) }
    }

    /// Every packet sent, with a timestamp, in ~/Library/Logs/PTZ Flow/VISCA.log when the `logVISCA` default is
    /// on (`defaults write io.github.ntschetterny.ptzflow logVISCA -bool YES`). For diagnosing camera quirks.
    /// A line of text in the VISCA log (when it's on).
    public static func note(_ text: @autoclosure () -> String) { trafficLog?.note(text()) }

    static let trafficLog: TrafficLog? = UserDefaults.standard.bool(forKey: "logVISCA") ? TrafficLog() : nil

    final class TrafficLog: @unchecked Sendable {
        private let handle: FileHandle?
        private let start = Date()
        init() {
            let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PTZ Flow")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("VISCA.log")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try? FileHandle(forWritingTo: url)
        }
        func note(_ text: String) {
            let t = String(format: "%.3f", Date().timeIntervalSince(start))
            handle?.write(Data("\(t) # \(text)\n".utf8))
        }
        func write(_ bytes: [UInt8]) {
            let t = String(format: "%.3f", Date().timeIntervalSince(start))
            let hex = bytes.dropFirst(8).map { String(format: "%02X", $0) }.joined(separator: " ")
            handle?.write(Data("\(t) \(hex)\n".utf8))
        }
    }

    private func receiveLoop() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, data.count > 8 {
                let bytes = Array(data)
                let sequence = bytes[4...7].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                self.handle(Array(bytes.dropFirst(8)), sequence: sequence)
            }
            if error == nil {
                self.receiveLoop()
            }
        }
    }

    /// Runs on `queue`. ACKs (`90 4y FF`) and completions (`90 5y FF`) are ignored; only inquiry replies are passed on.
    private func handle(_ payload: [UInt8], sequence: UInt32) {
        guard payload.count > 3, payload[1] == 0x50 else { return }
        // Only waiters expecting this reply's length (a stale reply of another kind is ignored).
        let fits = waiters.indices.filter { waiters[$0].length == 0 || waiters[$0].length == payload.count }
        guard !fits.isEmpty else { return }
        // Zoom and focus replies are the same length, so length alone can't tell them apart. The sequence
        // number can, once the camera is known to echo it.
        var pick: Int
        if let exact = fits.first(where: { waiters[$0].sequence == sequence }) {
            echoesSequence = true
            pick = exact
        } else {
            pick = fits[0]
            // Only an OLDER number than every waiter marks a late reply. (0.14.4 dropped every reply whose number
            // differed; drive commands sent between inquiries carry newer numbers, so most position readings
            // during a move were lost.)
            if echoesSequence && Int32(bitPattern: waiters[pick].sequence &- sequence) > 0 { return }
        }
        let w = waiters.remove(at: pick)
        w.deliver(payload)
    }
}

private final class Once: @unchecked Sendable {
    var done = false
}
