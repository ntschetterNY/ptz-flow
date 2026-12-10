import AppKit
import Foundation
import PTZFlowCore

/// Watches Ecamm Live for scene changes, so a scene picked in Ecamm itself (a click, Ecamm's own Stream Deck
/// keys, next/previous) runs the move mapped to that scene, the same as a PTZ Flow Stream Deck key does.
///
/// Finds Ecamm on this Mac over Bonjour, then asks for the live scene twice a second. The first time, Ecamm
/// asks whether to allow PTZ Flow (Ecamm › Settings › Remote Control). It only reads from Ecamm: it never
/// switches scenes, so it can't start a loop with the Stream Deck path (see `SceneFollower`).
@MainActor
final class EcammWatcher: NSObject, ObservableObject {
    enum Status: Equatable {
        case off
        case searching
        case waitingForApproval
        case denied
        case following
        case problem(String)

        var text: String {
            switch self {
            case .off: return "Off"
            case .searching: return "Looking for Ecamm Live on this Mac…"
            case .waitingForApproval: return "Waiting for you to allow PTZ Flow in Ecamm (Ecamm › Settings › Remote Control)"
            case .denied: return "Ecamm isn't allowing PTZ Flow. Tick PTZ Flow in Ecamm › Settings › Remote Control."
            case .following: return "Following Ecamm's scenes"
            case .problem(let text): return text
            }
        }
    }

    @Published private(set) var status: Status = .off
    /// Every scene in Ecamm right now.
    @Published private(set) var scenes: [EcammScene] = []
    /// The scene that's live in Ecamm.
    @Published private(set) var liveScene: EcammScene?
    @Published var enabled: Bool = UserDefaults.standard.object(forKey: "followEcammScenes") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "followEcammScenes")
            enabled ? start() : stop()
        }
    }

    /// Called for each scene Ecamm goes to, with whether it should move the camera.
    var onScene: (@MainActor (EcammScene, SceneFollower.Decision) -> Void)?

    /// Called whenever Ecamm's scene list is read, so the scene map can follow renamed scenes.
    var onScenes: (@MainActor ([EcammScene]) -> Void)?

    static let pollInterval: TimeInterval = 0.5

    private var follower = SceneFollower()
    private var browser: NetServiceBrowser?
    private var services: [NetService] = []
    private var client: EcammRemoteClient?
    private var clientService: NetService?
    private var pollTask: Task<Void, Never>?
    private var scenesFetched: TimeInterval = 0
    private var trying = Set<Int>()

    private let clientID: String = {
        if let id = UserDefaults.standard.string(forKey: "ecammClientID") { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: "ecammClientID")
        return id
    }()
    private let deviceName = Host.current().localizedName ?? "Mac"

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// PTZ Flow is about to switch Ecamm to `name` itself and run its move; don't run it a second time.
    func willSwitch(to name: String) {
        follower.willSwitch(to: name, at: now)
    }

    func start() {
        guard enabled, browser == nil else { return }
        status = .searching
        let browser = NetServiceBrowser()
        browser.delegate = self
        browser.schedule(in: .main, forMode: .common)
        browser.searchForServices(ofType: "_ecammliveremote._tcp.", inDomain: "local.")
        self.browser = browser
    }

    func stop() {
        browser?.stop()
        browser = nil
        services.forEach { $0.stop() }
        services = []
        disconnect()
        status = .off
    }

    private func disconnect() {
        pollTask?.cancel()
        pollTask = nil
        client = nil
        clientService = nil
        follower.reset()
        liveScene = nil
    }

    // MARK: Finding Ecamm

    fileprivate func found(_ service: NetService) {
        guard !services.contains(service) else { return }
        services.append(service)
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 10)
    }

    fileprivate func lost(_ service: NetService) {
        services.removeAll { $0 == service }
        if service == clientService {
            disconnect()
            if enabled { status = .searching }
        }
    }

    /// Ecamm on another Mac on the network also shows up over Bonjour; only the one that answers on this Mac's
    /// loopback address is ours (PTZ Flow switches scenes through AppleScript, so they're on the same Mac).
    fileprivate func resolved(_ service: NetService) {
        let port = service.port
        guard port > 0, client == nil, !trying.contains(port) else { return }
        trying.insert(port)
        let candidate = EcammRemoteClient(port: port, clientID: clientID, deviceName: deviceName)
        Task {
            defer { trying.remove(port) }
            do {
                let answer = try await candidate.connectionStatus()
                guard client == nil, enabled else { return }
                client = candidate
                clientService = service
                apply(permission: answer)
                startPolling()
            } catch {
                // Not on this Mac, or Ecamm is still starting up. Bonjour tells us again if it comes back.
            }
        }
    }

    private func apply(permission: String) {
        switch permission.lowercased() {
        case "allowed": status = .following
        case "denied": status = .denied
        default: status = .waitingForApproval
        }
    }

    // MARK: Following

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self, let client = self.client else { return }
                let ok = await self.poll(client)
                failures = ok ? 0 : failures + 1
                if failures >= 6 {
                    // Ecamm quit or stopped answering. Look for it again (its port changes on relaunch).
                    self.disconnect()
                    if self.enabled {
                        self.status = .searching
                        self.services.forEach { $0.resolve(withTimeout: 10) }
                    }
                    return
                }
                let wait = self.status == .following ? Self.pollInterval : 2
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    /// One look at Ecamm. Returns false when Ecamm didn't answer at all.
    private func poll(_ client: EcammRemoteClient) async -> Bool {
        if status != .following {
            guard var answer = try? await client.connectionStatus() else { return false }
            if answer.lowercased() == "not found" {
                // Ecamm has never heard of PTZ Flow: a real request adds it to the list and shows the prompt.
                // Only then: a client that was denied must not keep asking.
                await client.register()
                answer = (try? await client.connectionStatus()) ?? answer
            }
            apply(permission: answer)
            return true
        }
        do {
            let id = try await client.currentSceneID()
            guard !id.isEmpty else { return true }
            if scenes.isEmpty || now - scenesFetched > 30 || !scenes.contains(where: { $0.id == id }) {
                await refreshScenes(client)
            }
            let scene = scenes.first(where: { $0.id == id }) ?? EcammScene(id: id, name: id)
            let decision = follower.observe(scene, at: now)
            if decision != .unchanged {
                liveScene = scene
                onScene?(scene, decision)
            }
            return true
        } catch EcammRemoteError.http(let code, _) where code == 401 || code == 403 {
            if let answer = try? await client.connectionStatus() { apply(permission: answer) }
            return true
        } catch {
            return false
        }
    }

    private func refreshScenes(_ client: EcammRemoteClient) async {
        // Ecamm asks callers not to fetch lists more than every 2 seconds.
        guard now - scenesFetched >= 2 else { return }
        scenesFetched = now
        if let list = try? await client.scenes(), !list.isEmpty {
            scenes = list
            onScenes?(list)
        }
    }
}

// NetService calls back on the main run loop (it's scheduled there), so hopping onto the main actor is safe.
extension EcammWatcher: NetServiceBrowserDelegate, NetServiceDelegate {
    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated { found(service) }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated { lost(service) }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated { resolved(sender) }
    }
}
