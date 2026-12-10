import PTZFlowCore
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var updater: AutoUpdater

    var body: some View {
        VStack(spacing: 0) {
            AutoUpdateBanner()
            if !updater.isUpdating, model.showUpdateBanner, let release = model.availableUpdate {
                UpdateBanner(release: release, releasesPage: model.updateChecker.releasesPage) {
                    model.updateDismissed = true
                }
            }
            HStack(alignment: .top, spacing: 16) {
                MovesColumn().frame(width: 320)
                ControlColumn().frame(maxWidth: .infinity)
                // Scrolls, so the settings never make the window taller than the screen.
                ScrollView(.vertical) {
                    SideColumn().padding(.trailing, 10)
                }
                .frame(width: 310)
            }
            .padding(16)
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                PowerButtons()
            }
            ToolbarItem(placement: .primaryAction) {
                VersionBadge()
            }
            ToolbarItem(placement: .primaryAction) {
                Toggle(isOn: $model.isRecording) {
                    Label(model.isRecording ? "Recording" : "Record", systemImage: "record.circle")
                }
                .help("Recording is not built yet; this only pauses update notices for now.")
            }
        }
    }
}

/// "A new version is on GitHub" notice. Updating is manual for now (no Apple Developer ID yet):
/// download from the release page, or run scripts/update-from-source.sh.
struct UpdateBanner: View {
    let release: ReleaseInfo
    let releasesPage: URL
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("PTZ Flow \(release.version) is available on GitHub").bold()
                Text("You're on \(AppVersion.running). Download it from the release page, or run scripts/update-from-source.sh.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Later", action: dismiss)
            Link("Open on GitHub", destination: release.htmlURL)
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.blue.opacity(0.15))
    }
}

/// Shows an update in progress (or why it couldn't run).
struct AutoUpdateBanner: View {
    @EnvironmentObject var updater: AutoUpdater
    @State private var dismissed = false

    var body: some View {
        switch updater.state {
        case let .updating(text):
            bar(icon: "arrow.triangle.2.circlepath", color: .blue, text: text)
        case let .failed(text):
            bar(icon: "exclamationmark.triangle.fill", color: .orange, text: text + " You can still run scripts/update-from-source.sh.")
        case let .unavailable(text):
            bar(icon: "exclamationmark.triangle.fill", color: .orange, text: text)
        default:
            if updater.justUpdated && !dismissed {
                bar(icon: "checkmark.circle.fill", color: .green,
                    text: "Updated to version \(updater.version) (was \(updater.previousVersion ?? "?")).")
            }
        }
    }

    private func bar(icon: String, color: Color, text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text).font(.callout)
            Spacer()
            Button { dismissed = true } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .opacity(updater.justUpdated && updater.state != .checking ? 1 : 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(color.opacity(0.15))
    }
}

/// Left side, split in two: the four preset tiles (with a picture of where each one ends) on top,
/// and the selected move's settings underneath.
struct MovesColumn: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VSplitView {
            PresetGrid()
                .frame(minHeight: 220, idealHeight: 300)
                .padding(.bottom, 8)
            MoveEditor()
                .frame(minHeight: 260)
                .padding(.top, 8)
        }
    }
}

struct PresetGrid: View {
    @EnvironmentObject var model: AppModel
    private let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("PRESETS").font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Array(model.moves.prefix(4).enumerated()), id: \.element.id) { index, move in
                    PresetTile(number: index + 1, move: move)
                }
            }
            Text("Click a tile to go there. Stream Deck: /preset/1 to /preset/4")
                .font(.caption2).foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
    }
}

struct PresetTile: View {
    @EnvironmentObject var model: AppModel
    let number: Int
    let move: Move

    var body: some View {
        let selected = model.selectedMoveID == move.id
        let running = model.runningMoveID == move.id
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.black)
                if let thumb = model.thumbnails[move.id] {
                    Image(decorative: thumb, scale: 1).resizable().scaledToFill()
                } else {
                    Text("No picture yet.\nPress “Save end point”.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Text("\(number)")
                    .font(.caption.bold())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(running ? Color.green : Color.black.opacity(0.6)))
                    .foregroundStyle(.white)
                    .padding(4)
                if running {
                    VStack { Spacer(); ProgressView(value: model.progress).tint(.green) }.padding(4)
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? Color.accentColor : Color.clear, lineWidth: 2))
            Text(move.name).font(.caption).lineLimit(1)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            model.selectedMoveID = move.id
            model.run(moveID: move.id)
        }
        .contextMenu {
            Button("Save end point here") { model.captureEnd(for: move.id) }
            Button("Edit") { model.selectedMoveID = move.id }
        }
        .accessibilityLabel("Preset \(number), \(move.name)")
        .accessibilityAddTraits(.isButton)
    }
}

/// Settings for the selected move. The common case is just: save an end point, pick a time, done.
struct MoveEditor: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let i = model.moves.firstIndex(where: { $0.id == model.selectedMoveID }) {
                MoveSettings(move: $model.moves[i], presetNumber: i < 4 ? i + 1 : nil)
            } else {
                Text("Select a preset or move").foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Text("ALL MOVES").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { model.addMove() } label: { Label("New", systemImage: "plus") }
                    .buttonStyle(.borderless)
                    .help("Adds a move that ends where the camera is now")
            }
            List(selection: $model.selectedMoveID) {
                ForEach(Array(model.moves.enumerated()), id: \.element.id) { index, move in
                    HStack {
                        Text(index < 4 ? "\(index + 1)" : "·").monospacedDigit().foregroundStyle(.secondary).frame(width: 14)
                        Text(move.name)
                        Spacer()
                        let usedBy = model.scenes(using: move.id)
                        if !usedBy.isEmpty {
                            Text(usedBy.count == 1 ? usedBy[0] : "\(usedBy.count) scenes")
                                .font(.caption).foregroundStyle(.secondary)
                                .help(usedBy.joined(separator: ", "))
                        }
                        Button { model.run(moveID: move.id) } label: { Image(systemName: "play.fill") }
                            .buttonStyle(.borderless)
                    }
                    .tag(move.id)
                    .contextMenu {
                        Button("Delete “\(move.name)”", role: .destructive) { model.deleteMove(move.id) }
                    }
                }
                .onMove { from, to in
                    model.moves.move(fromOffsets: from, toOffset: to)
                    model.saveMoves()
                }
            }
            .frame(minHeight: 100)
            HStack {
                Text("Drag to reorder. The first four are the preset tiles.").font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Button("Store all on camera") { model.storeAllOnCamera() }
                    .font(.caption2)
                    .buttonStyle(.borderless)
                    .help("Saves every move into the camera's own presets (for Ecamm's BirdDog presets). The camera visits each shot, so do this off air.")
            }
        }
    }
}

struct MoveSettings: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var ecamm: EcammWatcher
    @Binding var move: Move
    let presetNumber: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let n = presetNumber { Text("\(n)").font(.caption.bold()).foregroundStyle(.secondary) }
                TextField("Name", text: $move.name)
                    .textFieldStyle(.plain)
                    .font(.headline)
                    .onSubmit { model.saveMoves() }
            }

            HStack {
                Button { model.captureEnd(for: move.id) } label: {
                    Label("Save end point", systemImage: "scope")
                }
                .help("Use where the camera is pointing now (and grab a preview picture)")
                Button { model.goTo(.end, of: move.id) } label: {
                    Label("Go", systemImage: "arrow.right.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .help("Glide straight to the end point")
            }

            Picker("Motion", selection: $move.motion) {
                ForEach(MotionStyle.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .font(.caption)
            .onChange(of: move.motion) { _, _ in model.saveMoves() }
            .help("PTZ Flow glide: the app steers the camera along a curve. Camera's own move: the BirdDog moves itself, like a preset recall. Try both and keep whichever looks better on air.")

            if move.motion == .camera {
                HStack {
                    Text("Speed").font(.caption)
                    Slider(value: Binding(get: { Double(move.cameraSpeed) }, set: { move.cameraSpeed = Int($0.rounded()) }),
                           in: 1...24, step: 1, onEditingChanged: { editing in
                        if !editing { model.saveMoves() }
                    })
                    Text("\(move.cameraSpeed)").font(.caption).monospacedDigit().frame(width: 40, alignment: .trailing)
                }
            } else {
                HStack {
                    Text("Time").font(.caption)
                    Slider(value: $move.duration, in: 0.5...30, step: 0.5, onEditingChanged: { editing in
                        if !editing { model.saveMoves() }
                    })
                    Text("\(move.duration, specifier: "%.1f") s").font(.caption).monospacedDigit().frame(width: 40, alignment: .trailing)
                }

                HStack {
                    Picker("Curve", selection: $move.easing) {
                        ForEach(Easing.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .onChange(of: move.easing) { _, _ in model.saveMoves() }
                }
                .font(.caption)
            }

            let usedBy = model.scenes(using: move.id)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: "rectangle.on.rectangle").foregroundStyle(.secondary)
                Text(usedBy.isEmpty ? "No Ecamm scene uses this shot yet. Pick shots for scenes in Ecamm scenes, on the right."
                     : "Ecamm scenes: " + usedBy.joined(separator: ", "))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption)

            HStack {
                Image(systemName: "camera.aperture").foregroundStyle(.secondary)
                Text(move.focus != nil ? "Focus: saved point"
                     : model.fixedFocus != nil ? "Focus: fixed point" : "Focus: automatic on arrival")
                    .foregroundStyle(.secondary)
                Spacer()
                Button(move.focus == nil ? "Save focus" : "Re-save") { model.captureFocus(for: move.id) }
                    .help("Get the shot sharp (Refocus now, or Nearer / Farther), then save. This move will go to exactly this focus every time.")
                if move.focus != nil {
                    Button("Clear") { model.clearFocus(for: move.id) }
                }
            }
            .font(.caption)
            .buttonStyle(.borderless)

            HStack {
                Image(systemName: "externaldrive").foregroundStyle(.secondary)
                Stepper(value: Binding(
                    get: { move.cameraPreset ?? model.cameraPresetNumber(for: move.id) },
                    set: { move.cameraPreset = $0; model.saveMoves() }
                ), in: 1...64) {
                    Text("Camera preset \(move.cameraPreset ?? model.cameraPresetNumber(for: move.id))")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Store on camera") { model.storeOnCamera(move.id) }
                    .help("Saves this shot (and its focus) into the camera's own preset, so Ecamm's BirdDog presets can recall it. Moves the camera there first.")
            }
            .font(.caption)
            .buttonStyle(.borderless)

            Toggle("Start AI tracking when it arrives", isOn: $move.trackAfterArriving)
                .font(.caption)
                .onChange(of: move.trackAfterArriving) { _, _ in model.saveMoves() }

            DisclosureGroup("Start point (optional)") {
                HStack {
                    Text(move.start == nil ? "None: starts from wherever the camera is" : "Set")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Save") { model.captureStart(for: move.id) }
                    if move.start != nil {
                        Button("Go") { model.goTo(.start, of: move.id) }
                        Button("Clear") { model.clearStart(for: move.id) }
                    }
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }
            .font(.caption)
        }
    }
}

struct ControlColumn: View {
    @EnvironmentObject var model: AppModel
    @State private var knob: CGSize = .zero

    var body: some View {
        controls
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, "+", "=", "-"], phases: [.down, .repeat, .up]) { press in
                if press.phase == .up {
                    model.releaseJog()
                    return .handled
                }
                switch press.key {
                case .leftArrow: model.nudge(dx: -1, dy: 0)
                case .rightArrow: model.nudge(dx: 1, dy: 0)
                case .upArrow: model.nudge(dx: 0, dy: 1)
                case .downArrow: model.nudge(dx: 0, dy: -1)
                case "+", "=": model.nudge(dx: 0, dy: 0, zoom: 1)
                case "-": model.nudge(dx: 0, dy: 0, zoom: -1)
                default: return .ignored
                }
                return .handled
            }
    }

    private var controls: some View {
        VStack(spacing: 16) {
            HStack {
                TextField("Camera IP address (e.g. 192.168.1.50)", text: $model.cameraHost)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.connect() }
                Button("Connect") { model.connect() }
                Circle().fill(model.connected ? Color.green : Color.gray).frame(width: 10, height: 10)
                    .accessibilityLabel(model.connected ? "Connected" : "Not connected")
            }

            PreviewPanel(video: model.video)

            HStack(spacing: 24) {
                joystick
                VStack(alignment: .leading, spacing: 8) {
                    Text("Zoom").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button { model.jog(x: 0, y: 0, zoom: -0.6) } label: { Image(systemName: "minus.magnifyingglass") }
                        Button { model.releaseJog() } label: { Image(systemName: "stop.fill") }
                        Button { model.jog(x: 0, y: 0, zoom: 0.6) } label: { Image(systemName: "plus.magnifyingglass") }
                    }
                    Button("Hold position") { model.stop() }
                    Text("Joystick speed").font(.caption).foregroundStyle(.secondary).padding(.top, 6)
                    HStack {
                        Text("Fine").font(.caption2)
                        Slider(value: $model.jogSpeed, in: 0.1...1).frame(width: 120)
                        Text("Fast").font(.caption2)
                    }
                    Text("Arrow keys nudge, + / − zoom").font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var joystick: some View {
        ZStack {
            Circle().fill(Color.gray.opacity(0.2)).frame(width: 160, height: 160)
            Circle().fill(Color.blue).frame(width: 54, height: 54).offset(knob)
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    var v = value.translation
                    let r = sqrt(v.width * v.width + v.height * v.height)
                    if r > 53 { v = CGSize(width: v.width / r * 53, height: v.height / r * 53) }
                    knob = v
                    model.jog(x: v.width / 53, y: v.height / 53)
                }
                .onEnded { _ in
                    knob = .zero
                    model.releaseJog()
                }
        )
        .accessibilityLabel("Pan and tilt joystick")
    }
}

struct SideColumn: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var ecamm: EcammWatcher
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("Focus") {
                Picker("Focus", selection: $model.focusMode) {
                    ForEach(FocusMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: model.focusMode) { _, _ in model.applyFocusMode() }
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.fixedFocus != nil
                         ? "Fixed focus point is on: every move goes back to it, and the camera never refocuses on its own."
                         : model.focusMode == .manual
                         ? "Focus stays where you set it."
                         : "Focus holds during a move, then the camera focuses once when it arrives and stays locked. AI tracking uses continuous focus while it follows someone.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { model.refocus() } label: { Label("Refocus now", systemImage: "scope") }
                        .help("One Push focus on whatever is in the shot now (Stream Deck: /focus)")
                    HStack {
                        Button { model.nudgeFocus(farther: false) } label: { Label("Nearer", systemImage: "minus.magnifyingglass") }
                        Button { model.nudgeFocus(farther: true) } label: { Label("Farther", systemImage: "plus.magnifyingglass") }
                    }
                    .help("Fine-tune focus by hand, then use Save focus on a move to keep it for that scene")
                    Divider()
                    HStack {
                        Image(systemName: "scope").foregroundStyle(model.fixedFocus != nil ? Color.accentColor : .secondary)
                        Text(model.fixedFocus != nil ? "Fixed focus point: on" : "Fixed focus point: off")
                            .font(.caption)
                    }
                    HStack {
                        Button(model.fixedFocus == nil ? "Set to current focus" : "Re-set") { model.captureFixedFocus() }
                            .help("Get the shot sharp (Refocus now, or Nearer / Farther), then set. Every move will go to exactly this focus.")
                        if model.fixedFocus != nil {
                            Button("Go to it") { model.goToFixedFocus() }
                                .help("Send the lens back to the fixed focus point now (Stream Deck: /focus/fixed)")
                            Button("Clear") { model.clearFixedFocus() }
                        }
                    }
                    Text("A move with its own saved focus goes to that focus instead.")
                        .font(.caption2).foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            GroupBox("Updates") {
                UpdateSettings()
            }

            GroupBox("Motion") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Run the motion test once, off-air (about a minute and a half; the camera moves around and comes back). It measures how this camera really moves, and PTZ Flow plans every glide from that.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if model.motionTestRunning {
                            Button("Stop test") { model.stopMotionTest() }
                            ProgressView(value: model.motionTestProgress).frame(maxWidth: 120)
                        } else {
                            Button("Run motion test") { model.runMotionTest() }
                        }
                        Text(model.motionTestStatus).font(.caption).foregroundStyle(.secondary)
                    }
                    if let summary = model.lastMoveSummary {
                        Text(summary).font(.caption).fixedSize(horizontal: false, vertical: true)
                    }
                    if let report = model.motionReport {
                        ScrollView {
                            Text(report).font(.caption2.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 160)
                    }
                    HStack {
                        Button("Show reports and move records") { model.showLogsFolder() }
                        Button("Re-learn camera speeds") { model.relearnCameraSpeeds() }
                            .help("Forget what has been learned and start again (use after a firmware update or a different camera)")
                    }
                    .font(.caption)
                }
            }

            GroupBox("Stream Deck") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Point a Web Requests key at:").font(.caption)
                    Text("http://127.0.0.1:\(String(ControlServer.defaultPort))/scene/Sermon")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Text("PTZ Flow switches Ecamm and moves the camera together.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let err = model.serverError {
                        Text(err).font(.caption).foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Ecamm scenes") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Move the camera when the scene changes in Ecamm", isOn: $ecamm.enabled)
                        .font(.caption)
                    Text("Each Ecamm scene uses one PTZ Flow shot; several scenes can share a shot. Clicking a scene in Ecamm, or a Stream Deck scene key, moves the camera to its shot.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    let linked = model.sceneMap.links.count
                    Button {
                        openWindow(id: EcammScenesWindow.id)
                    } label: {
                        Label("Pick shots for scenes…" + (linked > 0 ? " (\(linked) set)" : ""), systemImage: "list.bullet.rectangle")
                    }
                    .font(.caption)
                    .help("Opens a separate window listing every Ecamm scene with the shot it uses")
                    Text(ecamm.status.text)
                        .font(.caption2)
                        .foregroundStyle(ecamm.status == .following ? Color.green : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if ecamm.status == .following, let live = ecamm.liveScene {
                        let mapped = model.move(for: live)
                        Text("Live: \(live.label)" + (mapped.map { " → \($0.name)" } ?? " (no move set)"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            TurnOnSetting()
            TrackingPanel()

            GroupBox("Activity") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(model.log.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced())
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 180)
            }
        }
    }
}

/// Live NDI preview with the AI tracking boxes drawn on top. Click a person to follow them.
struct PreviewPanel: View {
    @EnvironmentObject var model: AppModel
    /// Observed on its own, so a new video frame redraws only the preview, not the whole window.
    @ObservedObject var video: VideoPipeline

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(Color.black)
                    VideoLayerView(renderer: video.renderer)
                        .frame(width: geo.size.width, height: geo.size.height)
                    if !video.hasVideo {
                        Text(video.status.text)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding()
                            .frame(width: geo.size.width, height: geo.size.height)
                    }
                    ForEach(Array(video.detections.enumerated()), id: \.offset) { _, d in
                        box(d.box, in: geo.size, color: .white.opacity(0.5), width: 1)
                    }
                    if let tracked = model.trackedBox {
                        box(tracked, in: geo.size, color: .green, width: 2.5)
                    }
                    if model.trackingEnabled {
                        let s = model.trackingSettings
                        Circle()
                            .stroke(Color.green.opacity(0.6), lineWidth: 1)
                            .frame(width: geo.size.width * s.deadzone * 2, height: geo.size.width * s.deadzone * 2)
                            .position(x: geo.size.width * s.framingX, y: geo.size.height * s.framingY)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { location in
                    model.chooseSubject(at: CGPoint(x: location.x / geo.size.width, y: location.y / geo.size.height))
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            HStack {
                Picker("NDI source", selection: Binding(
                    get: { video.selectedSourceName },
                    set: { name in
                        if let source = video.sources.first(where: { $0.name == name }) { video.connect(to: source) }
                    }
                )) {
                    if video.sources.isEmpty { Text("No sources").tag(video.selectedSourceName) }
                    ForEach(video.sources) { Text($0.name).tag($0.name) }
                }
                .frame(maxWidth: 320)
                Button("Find") { video.findAndConnect(cameraHost: model.cameraHost) }
                Picker("Quality", selection: $video.highQuality) {
                    Text("Standard").tag(false)
                    Text("High").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
                .help("High uses the camera's full-quality NDI stream: sharper, more network and CPU")
                if let info = video.streamInfo {
                    Text(info).monospacedDigit().foregroundStyle(.secondary)
                        .help("What the camera is sending. Standard is the camera's light proxy stream; High is the full stream Ecamm uses.")
                }
                Spacer()
                Text("NDI® is a registered trademark of Vizrt NDI AB.").font(.caption2).foregroundStyle(.tertiary)
            }
            .font(.caption)
            HStack {
                Text("Extra NDI addresses").font(.caption).foregroundStyle(.secondary)
                TextField("e.g. Proclaim PC's IP (the camera's IP is always checked)", text: $video.extraIPs)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .onSubmit { video.findAndConnect(cameraHost: model.cameraHost) }
            }
            .help("Over a VPN, NDI can't find sources automatically. PTZ Flow asks these addresses directly.")
        }
    }

    private func box(_ r: CGRect, in size: CGSize, color: Color, width: CGFloat) -> some View {
        Rectangle()
            .stroke(color, lineWidth: width)
            .frame(width: r.width * size.width, height: r.height * size.height)
            .position(x: r.midX * size.width, y: r.midY * size.height)
    }
}

struct PowerButtons: View {
    @EnvironmentObject var model: AppModel
    @State private var confirmOff = false

    var body: some View {
        Button { model.turnOn() } label: { Label("Turn On", systemImage: "power") }
            .help("Wake the camera and go to the Turn On shot")
        Button { confirmOff = true } label: { Label("Turn Off", systemImage: "moon.zzz") }
            .help("Tilt all the way down, zoom all the way out, then put the camera in standby")
            .confirmationDialog("Turn the camera off?", isPresented: $confirmOff) {
                Button("Park and turn off", role: .destructive) { model.turnOff() }
            } message: {
                Text("The camera tilts all the way down and zooms all the way out (to keep dust off the lens), then goes to standby.")
            }
        if let status = model.powerStatus {
            ProgressView().controlSize(.small)
            Text(status).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct TurnOnSetting: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        GroupBox("Camera power") {
            VStack(alignment: .leading, spacing: 6) {
                Picker("After Turn On, go to", selection: Binding(
                    get: { model.resolvedTurnOnMove?.id ?? "" },
                    set: { model.turnOnMoveID = $0.isEmpty ? nil : $0 }
                )) {
                    Text("Stay where it starts").tag("")
                    ForEach(model.moves) { Text($0.name).tag($0.id) }
                }
                .font(.caption)
                Text("Turn Off parks the lens facing down and zoomed out, then powers off. Stream Deck: /power/on and /power/off")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct TrackingPanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        GroupBox("AI tracking") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Follow the speaker", isOn: Binding(get: { model.trackingEnabled }, set: { model.setTracking($0) }))
                    .toggleStyle(.switch)
                Text("Runs on this Mac with Apple Vision. Click a person in the preview to switch who it follows.")
                    .font(.caption).foregroundStyle(.secondary)
                slider("Responsiveness", value: $model.trackingSettings.responsiveness, range: 0...1,
                       left: "Calm", right: "Quick")
                slider("Smoothness", value: Binding(
                    get: { 1 - (model.trackingSettings.acceleration - 40) / 360 },
                    set: { model.trackingSettings.acceleration = 40 + (1 - $0) * 360 }
                ), range: 0...1, left: "Snappy", right: "Silky")
                slider("Dead zone", value: $model.trackingSettings.deadzone, range: 0.02...0.25,
                       left: "Tight", right: "Loose")
                slider("Top speed", value: Binding(
                    get: { model.trackingSettings.maxPanStep },
                    set: { model.trackingSettings.maxPanStep = $0; model.trackingSettings.maxTiltStep = $0 / 2 }
                ), range: 20...200,
                       left: "Slow", right: "Fast")
                slider("Head room", value: Binding(
                    get: { 1 - model.trackingSettings.framingY },
                    set: { model.trackingSettings.framingY = 1 - $0 }
                ), range: 0.35...0.75, left: "Less", right: "More")
                Toggle("Slower when zoomed in", isOn: $model.trackingSettings.zoomAware)
                    .font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                        left: String, right: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption)
            HStack(spacing: 6) {
                Text(left).font(.caption2).foregroundStyle(.secondary)
                Slider(value: value, in: range)
                Text(right).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

/// The version in the toolbar, with the update state next to it. Click to check for an update now.
struct VersionBadge: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var updater: AutoUpdater

    var body: some View {
        Button {
            updater.check(install: true) { text in model.addLog(text) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon).foregroundStyle(color)
                Text("v\(updater.version)").font(.caption.monospacedDigit())
            }
        }
        .help(help)
        .disabled(updater.isUpdating || updater.state == .checking)
    }

    private var icon: String {
        switch updater.state {
        case .upToDate: return "checkmark.circle"
        case .checking, .updating: return "arrow.triangle.2.circlepath"
        case .failed, .unavailable: return "exclamationmark.triangle"
        case .idle: return "arrow.down.circle"
        }
    }

    private var color: Color {
        switch updater.state {
        case .upToDate: return .green
        case .failed, .unavailable: return .orange
        default: return .secondary
        }
    }

    private var help: String {
        switch updater.state {
        case .upToDate: return "PTZ Flow \(updater.buildLabel) is up to date. Click to check again."
        case .checking: return "Checking GitHub for a newer version…"
        case .updating: return "Updating: PTZ Flow will close and reopen by itself."
        case .failed(let t), .unavailable(let t): return t
        case .idle: return "PTZ Flow \(updater.buildLabel). Click to check for an update."
        }
    }
}

/// The pop-out window for the Ecamm scene list, so a long list doesn't stretch the main window.
struct EcammScenesWindow: View {
    static let id = "ecamm-scenes"
    @EnvironmentObject var ecamm: EcammWatcher

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pick the PTZ Flow shot each Ecamm scene uses. Several scenes can share one shot.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(ecamm.status.text)
                .font(.caption2)
                .foregroundStyle(ecamm.status == .following ? Color.green : Color.secondary)
            Divider()
            ScrollView(.vertical) {
                EcammSceneShots().padding(.trailing, 8)
            }
        }
        .padding(16)
        .frame(minWidth: 380, idealWidth: 420, minHeight: 260, idealHeight: 520)
    }
}

/// Every Ecamm scene, each with a picker for the shot it uses. Scenes linked earlier that Ecamm doesn't list
/// right now (Ecamm closed, or the scene deleted) are shown too, so they can be changed or cleared.
struct EcammSceneShots: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var ecamm: EcammWatcher

    private struct Row: Identifiable {
        var id: String
        var label: String
        var scene: EcammScene?
        var name: String
    }

    private var rows: [Row] {
        var out = ecamm.scenes.map { Row(id: $0.id, label: $0.label, scene: $0, name: $0.name) }
        for link in model.sceneMap.links where !ecamm.scenes.contains(where: { s in
            link.sceneID == s.id || s.matches(link.scene)
        }) {
            out.append(Row(id: "name:" + link.scene.lowercased(), label: link.scene + (ecamm.scenes.isEmpty ? "" : " (not in Ecamm)"),
                           scene: nil, name: link.scene))
        }
        return out
    }

    var body: some View {
        let rows = rows
        VStack(alignment: .leading, spacing: 3) {
            if rows.isEmpty {
                Text("Ecamm's scenes appear here once PTZ Flow is following Ecamm.")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            ForEach(rows) { row in
                HStack(spacing: 6) {
                    Circle()
                        .fill(isLive(row) ? Color.red : Color.clear)
                        .frame(width: 6, height: 6)
                    Text(row.label).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Picker("", selection: Binding<String>(
                        get: { shot(for: row) ?? "" },
                        set: { id in
                            let value = id.isEmpty ? nil : id
                            if let scene = row.scene { model.setShot(value, for: scene) }
                            else { model.setShot(value, forSceneNamed: row.name) }
                        }
                    )) {
                        Text("No move").tag("")
                        ForEach(model.moves) { move in Text(move.name).tag(move.id) }
                    }
                    .labelsHidden()
                    .font(.caption)
                    .frame(width: 150)
                }
            }
        }
    }

    private func shot(for row: Row) -> String? {
        if let scene = row.scene { return model.sceneMap.moveID(for: scene) }
        return model.sceneMap.moveID(forScene: row.name)
    }

    private func isLive(_ row: Row) -> Bool {
        guard let live = ecamm.liveScene else { return false }
        return row.scene?.id == live.id
    }
}

struct UpdateSettings: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var updater: AutoUpdater

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Update automatically when PTZ Flow opens", isOn: $updater.enabled)
                .font(.caption)
            HStack {
                Text(status).font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("Update now") {
                    updater.check(install: true) { text in model.addLog(text) }
                }
                .font(.caption)
                .disabled(updater.isUpdating || updater.sourceDir == nil)
            }
        }
    }

    private var status: String {
        switch updater.state {
        case .idle: return "Version \(updater.buildLabel)" + (updater.lastUpdateLine.map { ". Last update: \($0)" } ?? "")
        case .checking: return "Checking GitHub…"
        case .upToDate: return "Up to date: \(updater.buildLabel)"
        case .updating: return "Updating…"
        case .failed(let text), .unavailable(let text): return text
        }
    }
}
