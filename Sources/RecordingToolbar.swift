import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

@MainActor
final class RecordingController: NSObject, ObservableObject {
    struct Display: Identifiable {
        let id: CGDirectDisplayID
        let name: String
    }

    struct App: Identifiable, Equatable {
        let id: String
        let name: String
    }

    enum Phase: Equatable {
        case idle, starting, recording(Date), pausing(Date), paused(TimeInterval), resuming(TimeInterval), finishing

        var isRecording: Bool {
            switch self {
            case .recording, .pausing, .paused, .resuming: true
            default: false
            }
        }

        var canTogglePause: Bool {
            switch self {
            case .recording, .paused: true
            default: false
            }
        }

        var isPaused: Bool {
            switch self {
            case .paused, .resuming: true
            default: false
            }
        }

        func elapsed(at time: Date) -> TimeInterval {
            switch self {
            case .recording(let start), .pausing(let start): max(0, time.timeIntervalSince(start))
            case .paused(let duration), .resuming(let duration): duration
            default: 0
            }
        }
    }

    @Published var mode = RecordingMode.screen {
        didSet {
            guard mode != oldValue else { return }
            if mode == .app { microphone = true }
            showApp()
        }
    }
    @Published var microphone = true
    @Published private var appSystemAudio = true
    @Published private var otherSystemAudio = false
    var systemAudio: Bool {
        get { mode == .app ? appSystemAudio : otherSystemAudio }
        set {
            if mode == .app { appSystemAudio = newValue }
            else { otherSystemAudio = newValue }
        }
    }
    @Published var webcamSize = OutputSize.landscape
    @Published var displayID = CGMainDisplayID()
    @Published private(set) var displays: [Display] = []
    @Published private(set) var apps: [App] = []
    @Published var appID = UserDefaults.standard.string(forKey: "recordingApp") ?? "" {
        didSet {
            guard appID != oldValue else { return }
            UserDefaults.standard.set(appID, forKey: "recordingApp")
            showApp()
        }
    }
    @Published private(set) var area: AppArea?
    @Published private(set) var phase = Phase.idle
    @Published private(set) var preview: AVCaptureVideoPreviewLayer?
    @Published private(set) var error: String?

    private var panel: NSPanel?
    private var stopItem: NSStatusItem?
    private var screen: (any MovieRecorder)?
    private var camera: CameraRecorder?
    private var webcamOverlay: NSPanel?
    private var capture: Capture?
    private var hiddenWindows: [NSWindow] = [] {
        didSet { Self.hidesEditor = !hiddenWindows.isEmpty }
    }
    private(set) static var hidesEditor = false
    private var areaPicker: AreaPicker?

    private struct Capture {
        let id = UUID()
        let url: URL
        let size: OutputSize?
        let mode: RecordingMode
    }

    var completed: ((RecordingResult) -> Void)?
    var willStart: (() -> Void)?
    var isBusy: Bool { phase != .idle }

    func toggle() {
        switch phase {
        case .recording, .paused: stop()
        case .idle:
            if panel?.isVisible == true { close() }
            else { show() }
        default: break
        }
    }

    func close() {
        guard phase == .idle else { return }
        panel?.orderOut(nil)
        closeAreaPicker()
        area = nil
        restoreEditor()
    }

    private func restoreEditor() {
        for window in hiddenWindows { window.makeKeyAndOrderFront(nil) }
        if !hiddenWindows.isEmpty { hiddenWindows = [] }
    }

    private var selectedApp: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: appID).first
    }

    /// Brings the app to the front and offers to select a part of its window.
    private func showApp() {
        closeAreaPicker()
        area = nil
        guard phase == .idle, mode == .app, panel?.isVisible == true, let app = selectedApp, let url = app.bundleURL else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, _ in }
        if RecordingPreferences.asksForArea { pickArea(of: app) }
    }

    func toggleArea() {
        guard phase == .idle, let app = selectedApp else { return }
        let hadArea = area != nil
        closeAreaPicker()
        area = nil
        if !hadArea { pickArea(of: app) }
    }

    private func pickArea(of app: NSRunningApplication) {
        areaPicker = AreaPicker(app: app) { [weak self] area in
            self?.area = area
            self?.panel?.makeKey()
        }
        panel?.orderFrontRegardless()
    }

    private func closeAreaPicker() {
        areaPicker?.close()
        areaPicker = nil
    }

    /// The editor would cover what is about to be recorded. It returns with the
    /// finished recording, or when the toolbar closes.
    private func hideEditor() {
        guard RecordingPreferences.hidesEditor else { return }
        let windows = NSApp.windows.filter {
            $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) && !$0.styleMask.contains(.fullScreen)
        }
        guard !windows.isEmpty else { return }
        hiddenWindows = windows
        for window in windows { window.orderOut(nil) }
    }

    func refreshApps() {
        let running = NSWorkspace.shared.runningApplications.compactMap { app -> App? in
            guard app.activationPolicy == .regular, app != .current,
                  let id = app.bundleIdentifier, let name = app.localizedName else { return nil }
            return App(id: id, name: name)
        }
        apps = running.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard phase == .idle, !apps.contains(where: { $0.id == appID }) else { return }
        // Start with the app that was in use before Cut.
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[CFString: Any]] ?? []
        let front = windows.lazy.compactMap { info in
            (info[kCGWindowOwnerPID] as? pid_t).flatMap(NSRunningApplication.init(processIdentifier:))?.bundleIdentifier
        }.first { id in apps.contains { $0.id == id } }
        if let id = front ?? apps.first?.id { appID = id }
    }

    func openRecordingsFolder() {
        error = nil
        do {
            let folder = try RecordingFiles.prepareFolder()
            if !NSWorkspace.shared.open(folder) {
                error = "Could not open Cut Recordings in Finder."
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func show() {
        let screens = NSScreen.screens
        displays = screens.compactMap { monitor in
            Self.identifier(of: monitor).map { Display(id: $0, name: monitor.localizedName) }
        }
        if !displays.contains(where: { $0.id == displayID }) {
            displayID = displays.first?.id ?? CGMainDisplayID()
        }
        refreshApps()
        error = nil
        let firstOpening = panel == nil
        if panel == nil {
            let window = ToolbarPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: false)
            window.title = "Cut Recording"
            window.isReleasedWhenClosed = false
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = true
            window.isFloatingPanel = true
            window.level = .floating
            window.isMovableByWindowBackground = true
            window.hidesOnDeactivate = false
            window.allowsToolTipsWhenApplicationIsInactive = true
            window.isExcludedFromWindowsMenu = true
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            window.contentViewController = NSHostingController(rootView: RecordingToolbar(controller: self).environment(\.colorScheme, .dark))
            panel = window
        }
        guard let panel else { return }
        resizePanel(initial: firstOpening)
        hideEditor()
        panel.makeKeyAndOrderFront(nil)
        showApp()
    }

    private static func identifier(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    func resizePanel(initial: Bool = false) {
        guard let panel, let view = panel.contentView,
              let monitor = (initial ? nil : panel.screen)
                  ?? NSScreen.screens.first(where: { Self.identifier(of: $0) == displayID })
                  ?? NSScreen.main else { return }
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        let frame = RecordingPanelGeometry.frame(size: size, screen: monitor.visibleFrame,
                                                  preservingTopLeftOf: initial ? nil : panel.frame)
        if panel.frame != frame { panel.setFrame(frame, display: panel.isVisible) }
    }

    func start() {
        guard phase == .idle else { return }
        error = nil
        willStart?()
        phase = .starting
        let mode = mode
        let mic = microphone
        let systemAudio = systemAudio
        let targetDisplay = displayID
        let targetApp = selectedApp
        let targetArea = area
        closeAreaPicker()
        let size = mode == .webcam ? webcamSize : nil
        Task { [self] in
            do {
                if mode.includesScreen { try Self.requireScreenAccess() }
                if mode.includesWebcam {
                    try await Self.requireAccess(.video, label: "Camera")
                }
                if mic { try await Self.requireAccess(.audio, label: "Microphone") }
                let url = try RecordingFiles.destination(mode: mode)
                let capture = Capture(url: url, size: size, mode: mode)
                self.capture = capture
                let onEvent: @Sendable (RecordingEvent) -> Void = { [weak self = self] event in
                    Task { @MainActor in self?.receive(event, id: capture.id) }
                }
                switch mode {
                case .screen, .screenWithWebcam:
                    if mode.includesWebcam { try await showWebcamOverlay(on: targetDisplay, onEvent: onEvent) }
                    try await startScreen(displayID: targetDisplay, microphone: mic,
                                          systemAudio: systemAudio, url: url, onEvent: onEvent)
                case .app:
                    guard let app = targetApp else {
                        throw CutError.message("Open the app you want to record, then try again.")
                    }
                    let recorder = AppRecorder(onEvent: onEvent)
                    screen = recorder
                    try await recorder.start(app: app, area: targetArea, microphone: mic, systemAudio: systemAudio, url: url)
                case .webcam:
                    let recorder = CameraRecorder(onEvent: onEvent)
                    camera = recorder
                    recorder.start(microphone: mic, url: url)
                }
            } catch CutError.recordingAreaUnavailable {
                if phase == .starting {
                    await fail(CutError.recordingAreaUnavailable.localizedDescription, recover: false)
                    if let targetApp { pickArea(of: targetApp) }
                }
            } catch {
                if phase == .starting { await fail(error.localizedDescription, recover: false) }
            }
        }
    }

    private func showWebcamOverlay(on displayID: CGDirectDisplayID, onEvent: @escaping @Sendable (RecordingEvent) -> Void) async throws {
        func monitorBounds() -> CGRect? {
            NSScreen.screens.first { Self.identifier(of: $0) == displayID }?.visibleFrame
        }
        let recorder = CameraRecorder(onEvent: onEvent)
        camera = recorder
        try await recorder.startPreview()
        guard let bounds = monitorBounds() else { throw CutError.message("The selected display is unavailable.") }
        let overlay = WebcamOverlay(frame: RecordingPanelGeometry.webcamFrame(on: bounds),
                                    preview: recorder.preview, dragBounds: monitorBounds)
        webcamOverlay = overlay
        overlay.orderFrontRegardless()
    }

    private func closeWebcamOverlay() {
        guard let webcamOverlay else { return }
        webcamOverlay.close()
        self.webcamOverlay = nil
    }

    private func startScreen(displayID: CGDirectDisplayID, microphone: Bool, systemAudio: Bool, url: URL,
                             onEvent: @escaping @Sendable (RecordingEvent) -> Void) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CutError.message("The selected display is unavailable. Reopen the recording toolbar and select a display.")
        }
        // Keep the webcam overlay in the display capture. Only the controls are excluded.
        let excluded = content.windows.filter { Int($0.windowID) == panel?.windowNumber }
        if excluded.isEmpty {
            // Some display modes omit floating panels from the window list.
            // Keep the toolbar off the display for the entire capture in that case.
            panel?.orderOut(nil)
            installStopItem()
        }
        let recorder = ScreenRecorder(onEvent: onEvent)
        screen = recorder
        try await recorder.start(display: display, excluding: excluded, microphone: microphone, systemAudio: systemAudio, url: url)
    }

    private static func requireAccess(_ type: AVMediaType, label: String) async throws {
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: return
        case .notDetermined:
            if await AVCaptureDevice.requestAccess(for: type) { return }
        default: break
        }
        throw CutError.message("Allow Cut in System Settings → Privacy & Security → \(label), then try again.")
    }

    private static func requireScreenAccess() throws {
        guard !CGPreflightScreenCaptureAccess() else { return }
        let key = "didRequestScreenRecording"
        if !UserDefaults.standard.bool(forKey: key) {
            UserDefaults.standard.set(true, forKey: key)
            if CGRequestScreenCaptureAccess() { return }
        }
        throw CutError.message("Allow Cut in System Settings → Privacy & Security → Screen & System Audio Recording. Reopen Cut, then try again.")
    }

    private func installStopItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Cut Recording")
            button.contentTintColor = .systemRed
            button.toolTip = "Cut Recording"
        }
        let menu = NSMenu()
        menu.addItem(withTitle: "Pause / Resume", action: #selector(pauseFromStatusItem), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Stop Recording", action: #selector(stopFromStatusItem), keyEquivalent: "").target = self
        item.menu = menu
        stopItem = item
    }

    @objc private func pauseFromStatusItem() { togglePause() }
    @objc private func stopFromStatusItem() { stop() }

    func togglePause() {
        guard phase.canTogglePause else { return }
        error = nil
        let previous = phase
        do {
            switch phase {
            case .recording(let start):
                phase = .pausing(start)
                if let screen { try screen.pause() }
                else { camera?.pause() }
            case .paused(let elapsed):
                phase = .resuming(elapsed)
                if let screen { try screen.resume() }
                else { camera?.resume() }
            default: break
            }
        } catch {
            phase = previous
            self.error = error.localizedDescription
        }
    }

    func stop() {
        guard phase.canTogglePause, let id = capture?.id else { return }
        phase = .finishing
        if let screen {
            Task {
                do { try await screen.stop() }
                catch {
                    if capture?.id == id { await fail(error.localizedDescription, recover: true) }
                }
            }
        } else {
            camera?.stop()
        }
    }

    /// Closes the file of a running recording. It stays in Cut Recordings.
    func saveBeforeQuitting() async {
        completed = nil
        while isBusy, !Task.isCancelled {
            stop()
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func receive(_ event: RecordingEvent, id: UUID) {
        guard let capture, capture.id == id else { return }
        switch event {
        case .started:
            guard phase == .starting else { return }
            if capture.mode == .webcam { preview = camera?.preview }
            phase = .recording(.now)
        case .paused:
            guard case .pausing = phase else { return }
            phase = .paused(phase.elapsed(at: .now))
        case .resumed:
            guard case .resuming(let elapsed) = phase else { return }
            phase = .recording(Date.now.addingTimeInterval(-elapsed))
        case .finished:
            let parts = screen?.completedFiles ?? []
            self.capture = nil
            screen = nil
            if capture.mode == .screenWithWebcam { camera?.stopPreview() }
            closeWebcamOverlay()
            camera = nil
            preview = nil
            phase = .finishing
            Task {
                do {
                    let result: RecordingResult
                    if capture.mode.includesScreen {
                        result = try await RecordingFiles.finishScreen(parts, at: capture.url)
                    } else {
                        result = try await RecordingFiles.finish(capture.url, size: capture.size)
                    }
                    reset()
                    panel?.orderOut(nil)
                    area = nil
                    restoreEditor()
                    completed?(result)
                } catch {
                    await recover(capture, completedParts: parts, message: error.localizedDescription)
                }
            }
        case .failed(let message):
            Task {
                if self.capture?.id == id { await fail(message, recover: true) }
            }
        }
    }

    private func fail(_ message: String, recover shouldRecover: Bool) async {
        let previous = capture
        capture = nil
        if let screen { try? await screen.stop() }
        let parts = screen?.completedFiles ?? []
        screen = nil
        if previous?.mode == .screenWithWebcam { camera?.stopPreview() }
        closeWebcamOverlay()
        camera = nil
        preview = nil
        if shouldRecover, let previous {
            await recover(previous, completedParts: parts, message: message)
        } else {
            reset()
            panel?.orderFront(nil)
            error = message
        }
    }

    private func recover(_ capture: Capture, completedParts: [URL], message: String) async {
        var readable: [URL] = []
        let candidates = completedParts.contains(capture.url) ? completedParts : [capture.url] + completedParts
        for file in candidates {
            if (try? await SourceVideo(url: file)) != nil { readable.append(file) }
        }
        reset()
        panel?.orderFront(nil)
        error = message
        if let first = readable.first {
            let names = readable.map(\.lastPathComponent).joined(separator: "\n")
            error = readable.count == 1 ? message + " Original saved as \(names)." : message + "\nSaved recording parts\n" + names
            restoreEditor()
            completed?(RecordingResult(url: first, size: nil))
            if completedParts.count > 1 { NSWorkspace.shared.activateFileViewerSelecting(readable) }
        }
    }

    private func reset() {
        if let stopItem { NSStatusBar.system.removeStatusItem(stopItem) }
        stopItem = nil
        phase = .idle
    }
}

private final class ToolbarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private struct RecordingToolbar: View {
    @ObservedObject var controller: RecordingController
    private let webcamSizes: [OutputSize] = [.landscape, .fullHD, .square, .portrait]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            switch controller.phase {
            case .idle: setup
            case .starting: activity("Preparing recording…")
            case .recording, .pausing, .paused, .resuming: active
            case .finishing: activity("Saving recording…")
            }
            if let error = controller.error {
                Text(error).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .padding(10)
        .frame(width: panelWidth)
        .fixedSize(horizontal: true, vertical: true)
        .background {
            RoundedRectangle(cornerRadius: 11).fill(Color(white: 0.10))
                .gesture(WindowDragGesture())
        }
        .overlay {
            RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.12), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .buttonStyle(CutButtonStyle())
        .tint(.gray)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            controller.refreshApps()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            controller.refreshApps()
        }
        .onChange(of: controller.phase) { _, _ in controller.resizePanel() }
        .onChange(of: controller.mode) { _, _ in controller.resizePanel() }
        .onChange(of: controller.area) { _, _ in controller.resizePanel() }
        .onChange(of: controller.error) { _, _ in controller.resizePanel() }
    }

    private var panelWidth: CGFloat {
        guard controller.phase.isRecording else { return 376 }
        guard controller.mode == .webcam else { return 230 }
        return previewSize.width + 20
    }

    private var previewSize: CGSize {
        let dimensions = controller.webcamSize.dimensions
        let scale = min(320 / dimensions.width, (168 * 16 / 9) / dimensions.height)
        return CGSize(width: dimensions.width * scale, height: dimensions.height * scale)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                CutSegments(title: "Recording Mode", items: [
                    .init(value: .screen, label: "Screen", command: .recordScreen),
                    .init(value: .app, label: "App", command: .recordApp,
                          help: "Record one app, with the sound from both sides of a call"),
                    .init(value: .webcam, label: "Webcam", command: .recordWebcam),
                    .init(value: .screenWithWebcam, label: "Both", command: .recordBoth),
                ], selection: $controller.mode)
                Spacer(minLength: 4)
                Button(action: controller.start) {
                    Label("Record", systemImage: "record.circle")
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(CutButtonStyle(recording: true))
                .focusEffectDisabled()
                .command(.record)
                Button(action: controller.close) { Image(systemName: "xmark") }
                    .buttonStyle(CutButtonStyle(iconOnly: true))
                    .accessibilityLabel("Close Recording Toolbar")
                    .keyboardShortcut(.cancelAction)
                    .help("Close (Esc)")
            }
            if controller.mode == .app {
                HStack(spacing: 8) {
                    Picker("App", selection: $controller.appID) {
                        ForEach(controller.apps) { app in Text(app.name).tag(app.id) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .frame(maxWidth: 230, alignment: .leading)
                    .help("App to record")
                    Spacer(minLength: 0)
                    Button(controller.area == nil ? "Select Area" : "Whole App", action: controller.toggleArea)
                        .focusEffectDisabled()
                        .command(.area, help: controller.area == nil ? "Record only a part of the window"
                                 : "Record the whole app again")
                }
            } else if controller.mode.includesScreen, controller.displays.count > 1 {
                Picker("Display", selection: $controller.displayID) {
                    ForEach(controller.displays) { display in Text(display.name).tag(display.id) }
                }
                .labelsHidden()
                .frame(maxWidth: 190)
                .help("Display to record")
            }
            HStack(spacing: 10) {
                if controller.mode == .webcam {
                    Picker("Webcam Format", selection: $controller.webcamSize) {
                        ForEach(webcamSizes) { size in
                            Text(size.ratio).tag(size).help(size.menuLabel)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 182)
                    .focusEffectDisabled()
                }
                Toggle("Microphone", isOn: $controller.microphone)
                    .command(.microphone, help: "Record your voice")
                if controller.mode.includesScreen {
                    Toggle("System Audio", isOn: $controller.systemAudio)
                        .command(.systemAudio, help: "Record everything your Mac plays, also with headphones")
                }
                Spacer(minLength: 0)
                Button(action: controller.openRecordingsFolder) {
                    Image(systemName: "folder")
                }
                .buttonStyle(CutButtonStyle(iconOnly: true))
                .accessibilityLabel("Open Cut Recordings in Finder")
                .command(.recordings)
            }
            .toggleStyle(.checkbox)
        }
    }

    private func activity(_ label: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(label)
            Spacer()
        }
    }

    private var active: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "record.circle.fill")
                    .foregroundStyle(controller.phase.isPaused ? Color.secondary : .red)
                    .allowsHitTesting(false)
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    Text(cutClock(controller.phase.elapsed(at: tick.date))).monospacedDigit()
                }
                .allowsHitTesting(false)
                Spacer(minLength: 2)
                let pauseLabel = controller.phase.isPaused ? "Resume Recording" : "Pause Recording"
                Button(action: controller.togglePause) {
                    Image(systemName: controller.phase.isPaused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(CutButtonStyle(iconOnly: true, recording: !controller.phase.isPaused))
                .accessibilityLabel(pauseLabel)
                .command(.pauseRecording, help: pauseLabel)
                .disabled(!controller.phase.canTogglePause)
                Button(action: controller.stop) {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill")
                        Text("Stop")
                    }
                    .fixedSize()
                }
                    .focusEffectDisabled()
                    .commandHelp(.recorder, "Stop Recording")
                .disabled(!controller.phase.canTogglePause)
            }
            if let layer = controller.preview {
                CameraPreview(layer: layer)
                    .frame(width: previewSize.width, height: previewSize.height)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .help("Drag to move the webcam preview")
                    .accessibilityLabel("Webcam Preview")
            }
        }
    }
}

private struct CameraPreview: NSViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer

    func makeNSView(context: Context) -> NSView {
        let view = RecordingDragView()
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class WebcamOverlay: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(frame: CGRect, preview: AVCaptureVideoPreviewLayer, dragBounds: @escaping () -> CGRect?) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Webcam Overlay"
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let face = RecordingDragView(frame: CGRect(origin: .zero, size: frame.size))
        face.dragBounds = dragBounds
        face.setAccessibilityElement(true)
        face.setAccessibilityLabel("Webcam Overlay")
        face.setAccessibilityHelp("Drag to move the webcam on the recorded display")
        face.wantsLayer = true
        let circle = CALayer()
        circle.frame = face.bounds
        let mask = CAShapeLayer()
        mask.frame = circle.bounds
        mask.path = CGPath(ellipseIn: mask.bounds, transform: nil)
        circle.mask = mask
        preview.frame = circle.bounds
        circle.addSublayer(preview)
        face.layer?.addSublayer(circle)
        contentView = face
    }
}

private final class RecordingDragView: NSView {
    private var anchor: NSPoint?
    var dragBounds: (() -> CGRect?)?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        anchor = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor, let window else { return }
        let location = window.convertPoint(toScreen: event.locationInWindow)
        let origin = NSPoint(x: location.x - anchor.x, y: location.y - anchor.y)
        if let bounds = dragBounds?() {
            window.setFrameOrigin(RecordingPanelGeometry.constrainedOrigin(origin, size: window.frame.size, on: bounds))
        } else {
            window.setFrameOrigin(origin)
        }
    }

    override func mouseUp(with event: NSEvent) { anchor = nil }
}
