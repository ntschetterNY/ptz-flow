import AppKit
import PTZFlowCore
import SwiftUI

@main
struct PTZFlowApp: App {
    @StateObject private var model = AppModel()

    init() {
        // Lets the window come to the front when started with `swift run` as well as from the .app bundle.
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("PTZ Flow \(AppVersion.running)") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.autoUpdater)
                .environmentObject(model.ecamm)
                .frame(minWidth: 1000, minHeight: 640)
                .preferredColorScheme(.dark)
        }
        Window("Ecamm Scenes", id: EcammScenesWindow.id) {
            EcammScenesWindow()
                .environmentObject(model)
                .environmentObject(model.ecamm)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 420, height: 520)
    }
}
