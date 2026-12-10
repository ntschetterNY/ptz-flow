import Foundation

/// Decides when each preview frame is shown.
///
/// Frames leave the camera at an even beat, but the network delivers them unevenly: a few arrive late, then two
/// land together. Showing each frame the moment it arrives makes that unevenness visible as judder, which is what
/// made the PTZ Flow preview look jumpy next to Ecamm's. Instead, the pacer maps the camera's own timestamp for
/// each frame onto this Mac's clock, plus a small fixed delay (`latency`), so frames are shown at the rhythm they
/// were captured at. The delay soaks up the network's unevenness.
///
/// All times are in seconds. `source` is the sender's timestamp, `arrival` is this Mac's clock when the frame came in.
public struct FramePacer: Sendable {
    /// How far behind live the preview runs. 50 ms (3 frames at 60 fps) hides normal Wi-Fi and VPN jitter.
    public var latency: Double
    /// Host time minus source time, plus the latency. nil until the first frame.
    public private(set) var offset: Double?
    private var lateRun = 0
    private var slackWindow: [Double] = []

    /// Frames in a row that must arrive too late before the delay is reset (one late frame is just a hiccup).
    static let lateRunLimit = 8
    /// Frames watched before the delay is trimmed back, if every one of them had far more slack than needed.
    static let slackWindowSize = 120

    public init(latency: Double = 0.05) {
        self.latency = latency
    }

    /// When to show a frame, on the host clock. A result equal to `arrival` means "show it now".
    public mutating func presentationTime(source: Double?, arrival: Double) -> Double {
        guard let source else { return arrival } // the sender gave no timestamp: show frames as they come
        guard let current = offset else { return anchor(source: source, arrival: arrival) }

        let time = source + current
        // The stream restarted or the camera's clock jumped: start over.
        if time > arrival + latency * 4 || time < arrival - 1 {
            return anchor(source: source, arrival: arrival)
        }
        // Late: show it now. If frames keep arriving late, the network got slower, so move the delay back.
        if time < arrival {
            lateRun += 1
            if lateRun >= Self.lateRunLimit { return anchor(source: source, arrival: arrival) }
            return arrival
        }
        lateRun = 0
        // The two clocks drift apart slowly. If every recent frame had lots of spare time, trim the delay.
        slackWindow.append(time - arrival)
        if slackWindow.count >= Self.slackWindowSize {
            let minSlack = slackWindow.min() ?? latency
            slackWindow.removeAll(keepingCapacity: true)
            if minSlack > latency * 2 {
                offset = current - (minSlack - latency)
                return source + (offset ?? current)
            }
        }
        return time
    }

    public mutating func reset() {
        offset = nil
        lateRun = 0
        slackWindow.removeAll()
    }

    private mutating func anchor(source: Double, arrival: Double) -> Double {
        offset = arrival + latency - source
        lateRun = 0
        slackWindow.removeAll(keepingCapacity: true)
        return arrival + latency
    }
}
