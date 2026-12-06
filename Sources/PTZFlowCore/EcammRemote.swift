import Foundation

// Ecamm Live's Remote Control API (v4.4), used to notice scene changes made in Ecamm itself
// (clicking a scene, Ecamm's own Stream Deck keys, next/previous) and run the move mapped to that scene.
//
// - Ecamm advertises the API over Bonjour as `_ecammliveremote._tcp`, on a port that changes every launch.
// - Every request is a plain HTTP GET with four identifying headers (see `EcammRemoteClient`).
// - The first request from a new client makes Ecamm ask "Allow PTZ Flow?". It can be changed later in
//   Ecamm › Settings › Remote Control.
// - `getCurrentScene` answers the live scene's UUID (as a one-element array). Ecamm's 2-second guidance
//   applies to `getInfo` only, so polling `getCurrentScene` twice a second is fine (Bitfocus Companion
//   polls it every 50 ms while confirming a switch).
// - `getSceneList` answers `{"items": [...]}`: each item has `UUID`, `title`, and for a group `Group: true`
//   with `Children`.
//
// Sources: Ecamm's "Automating Ecamm" article and the Remote API notes in bitfocus/companion-module-ecamm-live.

/// One Ecamm scene.
public struct EcammScene: Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    /// The group the scene sits in, if any.
    public var group: String?

    public init(id: String, name: String, group: String? = nil) {
        self.id = id
        self.name = name
        self.group = group
    }

    /// "Group - Scene" for a grouped scene, as Companion shows it, else just the name.
    public var label: String { group.map { "\($0) - \(name)" } ?? name }

    /// Whether a scene name typed into a move refers to this scene (case and outer spaces ignored).
    public func matches(_ text: String?) -> Bool {
        guard let text else { return false }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        return t.caseInsensitiveCompare(name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
            || t.caseInsensitiveCompare(label) == .orderedSame
    }
}

/// How Ecamm formats its answers. Pure, so it can be tested without Ecamm.
public enum EcammRemoteParse {
    /// Scalar answers come as a one-element JSON array (`["Allowed"]`); a bare JSON string or plain text is accepted too.
    public static func scalar(_ data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            return scalar(json)
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func scalar(_ value: Any) -> String {
        if let array = value as? [Any] { return array.first.map(scalar) ?? "" }
        if let s = value as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = value as? NSNumber { return n.stringValue }
        return ""
    }

    /// Flattens `getSceneList` (an `{items: [...]}` envelope, a bare array, or a keyed dictionary) into scenes.
    public static func scenes(_ data: Data) -> [EcammScene] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var out: [EcammScene] = []
        func walk(_ items: [Any], group: String?) {
            for case let item as [String: Any] in items {
                guard let id = (item["UUID"] as? String)?.trimmingCharacters(in: .whitespaces), !id.isEmpty else { continue }
                let title = ((item["title"] as? String) ?? (item["name"] as? String) ?? id)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if (item["Group"] as? Bool) == true {
                    walk(item["Children"] as? [Any] ?? [], group: title)
                } else {
                    out.append(EcammScene(id: id, name: title, group: group))
                }
            }
        }
        if let array = json as? [Any] {
            walk(array, group: nil)
        } else if let dict = json as? [String: Any] {
            if let items = dict["items"] as? [Any] {
                walk(items, group: nil)
            } else {
                walk(Array(dict.values), group: nil)
            }
        }
        return out
    }
}

/// Decides which scene changes seen in Ecamm should move the camera.
///
/// Loop protection with the Stream Deck path: a `/scene/<name>` request already switches Ecamm **and**
/// starts the move, so when the watcher then sees Ecamm land on that scene it must not start the move again.
/// `willSwitch(to:)` is called just before PTZ Flow switches Ecamm; a matching change seen within
/// `ownSwitchWindow` seconds is PTZ Flow's own and is ignored. The watcher itself never switches Ecamm,
/// so a scene change it sees can't bounce back.
public struct SceneFollower: Sendable {
    public enum Decision: Equatable, Sendable {
        /// Same scene as last time: nothing to do.
        case unchanged
        /// The first scene seen after connecting. Opening PTZ Flow (or Ecamm) never moves the camera.
        case baseline
        /// PTZ Flow switched to this scene itself (Stream Deck), and the move is already running.
        case ownSwitch
        /// Someone changed the scene in Ecamm: run the move mapped to it.
        case changed
    }

    /// How long after PTZ Flow switches Ecamm a matching change counts as its own.
    public var ownSwitchWindow: TimeInterval
    public private(set) var liveSceneID: String?
    private var pending: (name: String, time: TimeInterval)?

    public init(ownSwitchWindow: TimeInterval = 8) {
        self.ownSwitchWindow = ownSwitchWindow
    }

    /// PTZ Flow is about to switch Ecamm to `name` (and run its move).
    public mutating func willSwitch(to name: String, at time: TimeInterval) {
        pending = (name, time)
    }

    /// Lost Ecamm (quit, relaunched, approval withdrawn): the next scene seen is a new baseline.
    public mutating func reset() {
        liveSceneID = nil
        pending = nil
    }

    public mutating func observe(_ scene: EcammScene, at time: TimeInterval) -> Decision {
        if scene.id == liveSceneID { return .unchanged }
        let first = liveSceneID == nil
        liveSceneID = scene.id
        if let p = pending, time - p.time > ownSwitchWindow { pending = nil }
        if first { return .baseline }
        if let p = pending, scene.matches(p.name) {
            pending = nil
            return .ownSwitch
        }
        return .changed
    }
}

public enum EcammRemoteError: Error, LocalizedError, Sendable {
    case http(Int, String)
    case badResponse

    public var errorDescription: String? {
        switch self {
        case .http(let code, let body): return "Ecamm answered \(code)" + (body.isEmpty ? "" : ": \(body)")
        case .badResponse: return "Ecamm sent something unexpected"
        }
    }
}

/// Talks to one running copy of Ecamm Live.
public struct EcammRemoteClient: Sendable {
    public var host: String
    public var port: Int
    /// Must stay the same between launches, or Ecamm asks to approve PTZ Flow again.
    public var clientID: String
    public var clientName: String
    public var version: String
    /// This Mac's name, shown in Ecamm's Remote Control list.
    public var deviceName: String

    public init(host: String = "127.0.0.1", port: Int, clientID: String, clientName: String = "PTZ Flow",
                version: String = AppVersion.running, deviceName: String = "Mac") {
        self.host = host
        self.port = port
        self.clientID = clientID
        self.clientName = clientName
        self.version = version
        self.deviceName = deviceName
    }

    public func url(_ endpoint: String, query: [String: String] = [:]) -> URL? {
        var c = URLComponents()
        c.scheme = "http"
        c.host = host
        c.port = port
        c.path = "/" + endpoint
        if !query.isEmpty {
            // Ecamm (a Cocoa app) doesn't turn "+" back into a space, so encode spaces as %20.
            c.percentEncodedQuery = query.sorted { $0.key < $1.key }.map { key, value in
                let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
                let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(k)=\(v)"
            }.joined(separator: "&")
        }
        return c.url
    }

    public func get(_ endpoint: String, query: [String: String] = [:], timeout: TimeInterval = 3) async throws -> Data {
        guard let url = url(endpoint, query: query) else { throw EcammRemoteError.badResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("\(clientName)/\(version)", forHTTPHeaderField: "User-Agent")
        request.setValue(clientID, forHTTPHeaderField: "EcammLive-UUID")
        request.setValue(clientName, forHTTPHeaderField: "EcammLive-ClientName")
        request.setValue(deviceName, forHTTPHeaderField: "EcammLive-DeviceName")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw EcammRemoteError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw EcammRemoteError.http(http.statusCode, String(decoding: data.prefix(200), as: UTF8.self))
        }
        return data
    }

    /// `Allowed`, `Denied`, `Pending` or `Not Found`. Ecamm may hold this first request while it asks the
    /// person to approve PTZ Flow, so it gets a long timeout.
    public func connectionStatus() async throws -> String {
        EcammRemoteParse.scalar(try await get("getConnectionStatus", timeout: 30))
    }

    /// Makes Ecamm list PTZ Flow in Settings › Remote Control and show its "Allow?" prompt.
    /// `getConnectionStatus` only reads Ecamm's permission list and answers "Not Found" forever for a
    /// client Ecamm hasn't heard from; a real data request is what adds the entry. The answer itself
    /// doesn't matter (Ecamm sends an empty `{}` or an error until approved).
    public func register() async {
        _ = try? await get("getInfo", timeout: 30)
    }

    /// UUID of the live scene.
    public func currentSceneID() async throws -> String {
        EcammRemoteParse.scalar(try await get("getCurrentScene", timeout: 2))
    }

    public func scenes() async throws -> [EcammScene] {
        EcammRemoteParse.scenes(try await get("getSceneList", timeout: 5))
    }
}
