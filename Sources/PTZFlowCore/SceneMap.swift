import Foundation

/// Which PTZ Flow shot each Ecamm scene uses. It starts from Ecamm's side: every Ecamm scene picks one shot,
/// and several scenes can share the same shot (say "Sermon", "Sermon + lower third" and "Sermon notes" all
/// use "Pulpit close").
public struct SceneMap: Codable, Equatable, Sendable {
    public struct Link: Codable, Equatable, Sendable {
        /// The scene's name in Ecamm (what Stream Deck keys and `/scene/<name>` use).
        public var scene: String
        /// Ecamm's own id for the scene, once known, so the link survives renaming the scene in Ecamm.
        public var sceneID: String?
        /// The PTZ Flow move (shot) this scene goes to.
        public var moveID: String

        public init(scene: String, sceneID: String? = nil, moveID: String) {
            self.scene = scene
            self.sceneID = sceneID
            self.moveID = moveID
        }
    }

    public private(set) var links: [Link]

    public init(links: [Link] = []) {
        self.links = links
    }

    /// The map older versions implied: each move named at most one Ecamm scene.
    public static func migrating(from moves: [Move]) -> SceneMap {
        var map = SceneMap()
        for move in moves {
            if let name = move.ecammScene?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
               map.moveID(forScene: name) == nil {
                map.links.append(Link(scene: name, moveID: move.id))
            }
        }
        return map
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(b.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    private func index(name: String, id: String?) -> Int? {
        if let id, let i = links.firstIndex(where: { $0.sceneID == id }) { return i }
        return links.firstIndex { Self.same($0.scene, name) }
    }

    /// The shot for a scene by name (Stream Deck), case and outer spaces ignored.
    public func moveID(forScene name: String) -> String? {
        index(name: name, id: nil).map { links[$0].moveID }
    }

    /// The shot for a scene Ecamm reported: matched by Ecamm's id first, then by name (also "Group - Scene").
    public func moveID(for scene: EcammScene) -> String? {
        if let i = links.firstIndex(where: { $0.sceneID == scene.id }) { return links[i].moveID }
        return links.first { scene.matches($0.scene) }?.moveID
    }

    /// Points a scene at a shot, or clears it with nil.
    public mutating func set(_ moveID: String?, for scene: EcammScene) {
        set(moveID, scene: scene.name, id: scene.id)
    }

    public mutating func set(_ moveID: String?, scene name: String, id: String? = nil) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let i = index(name: name, id: id) {
            if let moveID {
                links[i] = Link(scene: name, sceneID: id ?? links[i].sceneID, moveID: moveID)
            } else {
                links.remove(at: i)
            }
        } else if let moveID {
            links.append(Link(scene: name, sceneID: id, moveID: moveID))
        }
    }

    /// Every scene name that uses a shot, in the order they were linked.
    public func scenes(using moveID: String) -> [String] {
        links.filter { $0.moveID == moveID }.map(\.scene)
    }

    /// A shot was deleted: its scenes no longer move the camera.
    public mutating func removeMove(_ moveID: String) {
        links.removeAll { $0.moveID == moveID }
    }

    /// Keeps names and ids in step with Ecamm's scene list: fills in the id of a link made by name, and
    /// follows a scene renamed in Ecamm. Returns true when anything changed (so it can be saved).
    @discardableResult
    public mutating func refresh(from scenes: [EcammScene]) -> Bool {
        var changed = false
        for i in links.indices {
            if let id = links[i].sceneID, let scene = scenes.first(where: { $0.id == id }) {
                if links[i].scene != scene.name {
                    links[i].scene = scene.name
                    changed = true
                }
            } else if links[i].sceneID == nil, let scene = scenes.first(where: { $0.matches(links[i].scene) }) {
                links[i].sceneID = scene.id
                links[i].scene = scene.name
                changed = true
            }
        }
        return changed
    }
}
