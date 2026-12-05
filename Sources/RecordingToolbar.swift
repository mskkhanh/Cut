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

    @Published var mode = RecordingMode.screen
    @Published var microphone = true
    @Published var systemAudio = false
    @Published var webcamSize = OutputSize.landscape
    @Published var displayID = CGMainDisplayID()
    @Published private(set) var displays: [Display] = []
    @Published private(set) var phase = Phase.idle
    @Published private(set) var preview: AVCaptureVideoPreviewLayer?
    @Published private(set) var error: String?

    private var panel: NSPanel?
    private var stopItem: NSStatusItem?
    private var screen: ScreenRecorder?
    private var camera: CameraRecorder?
    private var webcamOverlay: NSPanel?
    private var capture: Capture?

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
            window.isExcludedFromWindowsMenu = true
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            window.contentViewController = NSHostingController(rootView: RecordingToolbar(controller: self).environment(\.colorScheme, .dark))
            panel = window
        }
        guard let panel else { return }
        resizePanel(initial: firstOpening)
        panel.makeKeyAndOrderFront(nil)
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
                case .webcam:
                    let recorder = CameraRecorder(onEvent: onEvent)
                    camera = recorder
                    recorder.start(microphone: mic, url: url)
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
                    completed?(result)
                } catch {
                    await recover(capture, message: error.localizedDescription)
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
        screen = nil
        if previous?.mode == .screenWithWebcam { camera?.stopPreview() }
        closeWebcamOverlay()
        camera = nil
        preview = nil
        if shouldRecover, let previous {
            await recover(previous, message: message)
        } else {
            reset()
            panel?.orderFront(nil)
            error = message
        }
    }

    private func recover(_ capture: Capture, message: String) async {
        let readable = (try? await SourceVideo(url: capture.url)) != nil
        reset()
        panel?.orderFront(nil)
        error = readable ? message + " Original saved as \(capture.url.lastPathComponent)." : message
        if readable {
            completed?(RecordingResult(url: capture.url, size: nil))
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
        .onChange(of: controller.phase) { _, _ in controller.resizePanel() }
        .onChange(of: controller.mode) { _, _ in controller.resizePanel() }
        .onChange(of: controller.error) { _, _ in controller.resizePanel() }
    }

    private var panelWidth: CGFloat {
        guard controller.phase.isRecording else { return 336 }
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
                Picker("Recording Mode", selection: $controller.mode) {
                    ForEach(RecordingMode.allCases) { mode in
                        Text(mode == .screenWithWebcam ? "Both" : mode.rawValue)
                            .accessibilityLabel(mode.rawValue)
                            .help(mode.rawValue)
                            .tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 174, alignment: .leading)
                .focusEffectDisabled()
                Spacer(minLength: 4)
                Button(action: controller.start) {
                    Label("Record", systemImage: "record.circle")
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(CutButtonStyle(recording: true))
                .focusEffectDisabled()
                Button(action: controller.close) { Image(systemName: "xmark") }
                    .buttonStyle(CutButtonStyle(iconOnly: true))
                    .accessibilityLabel("Close Recording Toolbar")
                    .keyboardShortcut(.cancelAction)
            }
            if controller.mode.includesScreen, controller.displays.count > 1 {
                Picker("Display", selection: $controller.displayID) {
                    ForEach(controller.displays) { display in Text(display.name).tag(display.id) }
                }
                .labelsHidden()
                .frame(maxWidth: 190)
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
                if controller.mode.includesScreen {
                    Toggle("System Audio", isOn: $controller.systemAudio)
                }
                Spacer(minLength: 0)
                Button(action: controller.openRecordingsFolder) {
                    Image(systemName: "folder")
                }
                .buttonStyle(CutButtonStyle(iconOnly: true))
                .accessibilityLabel("Open Cut Recordings in Finder")
                .help("Open Cut Recordings in Finder")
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
                .help("\(pauseLabel) (⌥⌘5)")
                .keyboardShortcut("5", modifiers: [.command, .option])
                .disabled(!controller.phase.canTogglePause)
                Button(action: controller.stop) {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill")
                        Text("Stop")
                    }
                    .fixedSize()
                }
                    .focusEffectDisabled()
                    .help("Stop Recording (⌘5)")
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
