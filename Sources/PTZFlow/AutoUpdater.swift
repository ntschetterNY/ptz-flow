import Foundation
import PTZFlowCore

/// Keeps a from-source install current. The build script records which folder the app was built from and
/// which commit, so when PTZ Flow opens it can ask GitHub whether `main` has moved on and, if so, run
/// scripts/update-from-source.sh in the background. That pulls, rebuilds, replaces the app in /Applications
/// and reopens it (about a minute). No Apple developer account is needed because the build happens on this Mac.
@MainActor
final class AutoUpdater: ObservableObject {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case updating(String)
        case failed(String)
        case unavailable(String)
    }

    @Published private(set) var state: State = .idle
    @Published var enabled: Bool = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "autoUpdate") }
    }

    /// Where the app was built from, and the commit, both written into Info.plist by scripts/build-app.sh.
    /// A copy built before that was recorded falls back to ~/ptz-flow, where the source normally lives.
    let sourceDir: String? = {
        if let dir = Bundle.main.infoDictionary?["PTZFlowSourceDir"] as? String, !dir.isEmpty { return dir }
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("ptz-flow").path
        return FileManager.default.fileExists(atPath: home + "/scripts/update-from-source.sh") ? home : nil
    }()
    let builtCommit: String? = Bundle.main.infoDictionary?["PTZFlowSourceCommit"] as? String

    /// The version this copy is, and the one that ran last time (to say "Updated to …" once after an update).
    let version = AppVersion.running
    let previousVersion: String? = {
        let last = UserDefaults.standard.string(forKey: "lastRunVersion")
        UserDefaults.standard.set(AppVersion.running, forKey: "lastRunVersion")
        return last
    }()
    var justUpdated: Bool { previousVersion != nil && previousVersion != version }

    /// Short commit this copy was built from, for display.
    var buildLabel: String {
        guard let c = builtCommit, c.count >= 7 else { return "v\(version)" }
        return "v\(version) (\(c.prefix(7)))"
    }

    /// The last line of the last update's log, so a failed background update isn't silent.
    var lastUpdateLine: String? {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return nil }
        return text.split(separator: "\n").last.map(String.init)
    }

    var logURL: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/PTZ Flow/update.log")
    }

    /// Checks GitHub and, if there is something newer and `install` is true, starts the update.
    func check(install: Bool, log: @escaping (String) -> Void) {
        guard let dir = sourceDir, !dir.isEmpty,
              FileManager.default.fileExists(atPath: dir + "/scripts/update-from-source.sh") else {
            state = .unavailable("This copy can't find its source folder (~/ptz-flow), so it can't update itself. Run scripts/update-from-source.sh in Terminal once.")
            return
        }
        guard state != .checking, !isUpdating else { return }
        state = .checking
        let built = builtCommit ?? ""
        Task.detached {
            let fetch = Self.run("cd \(Self.quote(dir)) && git fetch --quiet origin main && git rev-parse origin/main")
            // A build from a branch that already contains main (a test build) is not out of date: updating it
            // would rebuild the same branch, find it still differs from main, and restart the app forever.
            let latestSHA = fetch.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let contained = !built.isEmpty && !latestSHA.isEmpty && Self.run(
                "cd \(Self.quote(dir)) && git merge-base --is-ancestor \(Self.quote(latestSHA)) \(Self.quote(built))").status == 0
            await MainActor.run {
                guard fetch.status == 0 else {
                    self.state = .failed("Couldn't reach GitHub to check for updates.")
                    return
                }
                let latest = fetch.output.trimmingCharacters(in: .whitespacesAndNewlines)
                if latest.isEmpty || latest == built || contained {
                    self.state = .upToDate
                    return
                }
                guard install else {
                    self.state = .idle
                    return
                }
                self.startUpdate(dir: dir, log: log)
            }
        }
    }

    var isUpdating: Bool {
        if case .updating = state { return true }
        return false
    }

    /// Runs the update script detached from the app (it quits and reopens PTZ Flow when the build is done).
    func startUpdate(dir: String? = nil, log: @escaping (String) -> Void) {
        guard let dir = dir ?? sourceDir else { return }
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let cmd = "cd \(Self.quote(dir)) && nohup scripts/update-from-source.sh > \(Self.quote(logURL.path)) 2>&1 &"
        let p = Self.process(cmd)
        do {
            try p.run()
            state = .updating("Updating to the latest version. PTZ Flow will close and reopen by itself in about a minute.")
            log("Update found: rebuilding in the background, PTZ Flow will reopen when it's done")
        } catch {
            state = .failed("Couldn't start the update: \(error.localizedDescription)")
        }
    }

    // MARK: Shell

    nonisolated static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// A login shell, so git and swift are found the same way as in Terminal.
    nonisolated static func process(_ command: String) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", command]
        return p
    }

    nonisolated static func run(_ command: String) -> (status: Int32, output: String) {
        let p = process(command)
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
