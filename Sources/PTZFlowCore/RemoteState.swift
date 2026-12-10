import Foundation

/// What `GET /state` returns. The PTZ Flow Stream Deck plugin polls this to fill its dropdowns
/// (scenes, presets, moves) and to light up keys (live scene, running preset, tracking on).
public struct RemoteState: Codable, Equatable, Sendable {
    public struct MoveInfo: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        /// The Ecamm scene mapped to this move, if any.
        public var scene: String?
        /// 1...4 for the first four moves (the preset tiles), else nil.
        public var preset: Int?
        /// True when PTZ Flow has a picture of this move's end point (`GET /thumbnail/<id>`).
        public var hasThumbnail: Bool

        public init(id: String, name: String, scene: String?, preset: Int?, hasThumbnail: Bool) {
            self.id = id
            self.name = name
            self.scene = scene
            self.preset = preset
            self.hasThumbnail = hasThumbnail
        }
    }

    public var version: String
    /// The camera answered over VISCA.
    public var connected: Bool
    /// The move that's gliding right now.
    public var running: String?
    /// 0...1 progress of the running move.
    public var progress: Double
    /// The last move that was started (it stays set after the move arrives, so its key stays lit).
    public var lastMove: String?
    /// The last Ecamm scene PTZ Flow switched to.
    public var scene: String?
    public var tracking: Bool
    /// "Waking camera…" etc. while Turn On / Turn Off is working.
    public var power: String?
    public var focusMode: String
    /// Every scene name PTZ Flow knows: the ones mapped to moves, plus any it has switched to.
    public var scenes: [String]
    public var moves: [MoveInfo]
    /// Ecamm scene name -> the id of the shot it uses (several scenes can share one shot). 0.15.0 and later.
    public var sceneShots: [String: String]?

    public init(version: String, connected: Bool, running: String?, progress: Double, lastMove: String?,
                scene: String?, tracking: Bool, power: String?, focusMode: String, scenes: [String], moves: [MoveInfo],
                sceneShots: [String: String]? = nil) {
        self.version = version
        self.connected = connected
        self.running = running
        self.progress = progress
        self.lastMove = lastMove
        self.scene = scene
        self.tracking = tracking
        self.power = power
        self.focusMode = focusMode
        self.scenes = scenes
        self.sceneShots = sceneShots
        self.moves = moves
    }

    /// Moves as the plugin sees them: the first four are presets 1...4.
    /// `scene` names the first Ecamm scene that uses each shot (nil: the move's own legacy scene name).
    public static func moveInfos(_ moves: [Move], scene: ((String) -> String?)? = nil,
                                 hasThumbnail: (String) -> Bool) -> [MoveInfo] {
        moves.enumerated().map { i, m in
            MoveInfo(id: m.id, name: m.name,
                     scene: scene.map { $0(m.id) } ?? m.ecammScene.flatMap { $0.isEmpty ? nil : $0 },
                     preset: i < 4 ? i + 1 : nil, hasThumbnail: hasThumbnail(m.id))
        }
    }

    /// Scene names from the moves' mappings plus `extra`, in order, without duplicates (ignoring case).
    public static func sceneNames(_ moves: [Move], extra: [String] = []) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for name in moves.compactMap(\.ecammScene) + extra {
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            out.append(trimmed)
        }
        return out
    }
}

/// A live joystick command from a Stream Deck dial: `GET /jog/<pan>/<tilt>/<zoom>`, each -1...1.
/// The plugin re-sends it every ~100 ms while the dial turns; PTZ Flow stops the camera if the
/// commands stop arriving (see `deadman`), so a closed Stream Deck can never leave the camera drifting.
public struct RemoteJog: Equatable, Sendable {
    public var pan: Double
    public var tilt: Double
    public var zoom: Double

    /// Seconds without a new jog command before the camera is stopped.
    public static let deadman: TimeInterval = 0.4

    public init(pan: Double, tilt: Double, zoom: Double) {
        self.pan = pan
        self.tilt = tilt
        self.zoom = zoom
    }

    public var isStill: Bool { pan == 0 && tilt == 0 && zoom == 0 }

    /// ["jog", "0.5", "-0.2", "0"] -> pan 0.5, tilt -0.2, zoom 0. Values are clamped to -1...1.
    /// ["jog", "stop"] -> all zero. Missing axes are zero.
    public static func parse(_ route: [String]) -> RemoteJog? {
        guard route.first == "jog", route.count >= 2, route.count <= 4 else { return nil }
        if route.count == 2, route[1].lowercased() == "stop" { return RemoteJog(pan: 0, tilt: 0, zoom: 0) }
        var values: [Double] = []
        for text in route.dropFirst() {
            guard let v = Double(text), v.isFinite else { return nil }
            values.append(min(max(v, -1), 1))
        }
        while values.count < 3 { values.append(0) }
        return RemoteJog(pan: values[0], tilt: values[1], zoom: values[2])
    }
}
