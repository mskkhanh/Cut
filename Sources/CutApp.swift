import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@main
struct CutApp: App {
    @NSApplicationDelegateAdaptor private var delegate: CutAppDelegate
    @StateObject private var editor = EditorModel(projectStore: .local)
    @StateObject private var connections = PublishingConnections()
    @StateObject private var recorder = RecordingController()
    @StateObject private var voice = VoiceStudio()
    @StateObject private var podcast = PodcastStudio()
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var shortcuts = ShortcutStore.shared
    private var showExportOptions = State<Bool>(initialValue: false)
    private var exportRequest = State<(project: UUID, jobs: [VideoExportJob], plan: PublishPlan)?>(initialValue: nil)
    private var publishing = State<PublishRequest?>(initialValue: nil)
    private var publishDestination = State<PublishDestination?>(initialValue: nil)
    private var pendingRecording = State<(result: RecordingResult, placement: EditorModel.RecordingPlacement?)?>(initialValue: nil)
    private var recordingPlacement = State<EditorModel.RecordingPlacement?>(initialValue: nil)

    init() {
        // The system waits so long that tooltips seem to be missing.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 400])
        RecordingPreferences.register()
    }

    var body: some Scene {
        Window("Cut", id: "editor") {
            VStack(spacing: 0) {
                titleBar
                Divider()
                if editor.showsProjects {
                    ProjectBrowser(editor: editor, disabled: { projectActionsDisabled }, newProject: newProject,
                                   openProject: openProject)
                } else {
                    EditorView(editor: editor, podcast: podcast, openVideo: openVideo)
                }
            }
            .ignoresSafeArea(.container, edges: .top)
            .frame(minWidth: 842, minHeight: 665)
            .navigationTitle(editor.windowTitle)
            .tint(.gray)
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .onAppear {
                delegate.editor = editor
                delegate.voice = voice
                delegate.recorder = recorder
            }
            .task { editor.reloadProjects() }
            .alert("Cut", isPresented: Binding(get: { editor.error != nil }, set: { if !$0 { editor.error = nil } })) {
                Button("OK", role: .cancel) { editor.error = nil }
            } message: {
                Text(editor.error ?? "")
            }
            .onOpenURL(perform: openVideo)
            .onChange(of: editor.busy) { _, busy in
                if !busy, let recording = pendingRecording.wrappedValue {
                    pendingRecording.wrappedValue = nil
                    Self.importRecording(recording.result, at: recording.placement, into: editor)
                }
            }
            .sheet(isPresented: showExportOptions.projectedValue, onDismiss: startExport) {
                let project = editor.projectID
                let directory = editor.lastExportFolder ?? editor.exportSourceDirectory ?? .moviesDirectory
                ExportOptions(initialSize: editor.size, sizes: editor.outputSizes, name: editor.defaultExportName, directory: directory,
                              sourceSize: editor.source?.originalOutputDimensions,
                              connections: connections) { jobs, plan in
                    exportRequest.wrappedValue = (project, jobs, plan)
                    showExportOptions.wrappedValue = false
                }
            }
            .sheet(item: publishDestination.projectedValue, onDismiss: finishPublishing) { destination in
                if let request = publishing.wrappedValue {
                    PublishSheet(request: request, destination: destination) { title in
                        publishing.wrappedValue?.title = title
                    } openSpotifyAfterDismissal: { file in
                        if let exported = ProjectExport(file) { editor.recordProjectExports([exported], for: request.project) }
                        publishing.wrappedValue?.spotifyFile = file
                    }
                }
            }
        }
        .onChange(of: canOpenPendingPodcast, initial: true) { _, ready in
            if ready, let pending = podcast.pendingDraft,
               editor.open(pending.draft.video, size: pending.size, framing: .fill, podcast: pending.draft) {
                podcast.didOpenDraft()
                openWindow(id: "editor")
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1060, height: 744)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Project", action: newProject)
                    .keyboardShortcut(shortcuts[.newProject].keyboardShortcut)
                    .disabled(projectActionsDisabled)
                Button("Projects", action: showProjects)
                    .keyboardShortcut(shortcuts[.projects].keyboardShortcut)
                    .disabled(editor.showsProjects || projectActionsDisabled)
                Button("Open Video…", action: openVideo)
                    .keyboardShortcut(shortcuts[.openVideo].keyboardShortcut)
                    .disabled(projectActionsDisabled)
                Button("Recording Toolbar", action: showRecorder)
                    .keyboardShortcut(shortcuts[.recorder].keyboardShortcut)
                    .disabled(!canUseRecorder)
                Button(recorder.phase.isPaused ? "Resume Recording" : "Pause Recording", action: recorder.togglePause)
                    .keyboardShortcut(shortcuts[.pauseRecording].keyboardShortcut)
                    .disabled(!recorder.phase.canTogglePause)
                VoiceButton { Text("Voice") }
                    .keyboardShortcut(shortcuts[.voice].keyboardShortcut)
                PodcastButton(studio: podcast) { Text("Podcast") }
                    .keyboardShortcut(shortcuts[.podcast].keyboardShortcut)
                Button("Export…", action: showExport)
                    .keyboardShortcut(shortcuts[.export].keyboardShortcut)
                    .disabled(!editor.canExport || recorder.isBusy)
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Combine Clips", action: editor.combineClips)
                    .keyboardShortcut(shortcuts[.combineClips].keyboardShortcut)
                    .disabled(!editor.canCombineClips || editor.showsProjects)
                Button("Separate Clips", action: editor.separateClips)
                    .keyboardShortcut(shortcuts[.separateClips].keyboardShortcut)
                    .disabled(!editor.canSeparateClips || editor.showsProjects)
                Button("Trim Pauses", action: editor.cutPauses)
                    .keyboardShortcut(shortcuts[.trimPauses].keyboardShortcut)
                    .disabled(!editor.canTrimPauses || editor.showsProjects)
            }
        }

        Window("Voice", id: "voice") { VoiceView(studio: voice, editor: editor, podcast: podcast) }
            .defaultSize(VoiceView.initialSize).windowResizability(.contentMinSize)
            .defaultLaunchBehavior(.suppressed)

        Window("Podcast", id: "podcast") { PodcastView(studio: podcast, editor: editor) }
            .defaultSize(width: 680, height: 600)
            .defaultLaunchBehavior(.suppressed)

        Settings { SettingsView() }
    }

    private var titleBar: some View {
        HStack(spacing: 8) {
            Text(editor.windowTitle)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.leading, 90)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
            if !editor.showsProjects {
                Button(action: showProjects) { Image(systemName: "square.grid.2x2") }
                    .buttonStyle(CutButtonStyle(iconOnly: true))
                    .focusEffectDisabled()
                    .accessibilityLabel("Projects")
                    .commandHelp(.projects)
                    .disabled(projectActionsDisabled)
            }
            recordButton
            VoiceButton { Image(systemName: "waveform") }
                .buttonStyle(CutButtonStyle(iconOnly: true))
                .focusEffectDisabled()
                .accessibilityLabel("Voice")
                .commandHelp(.voice)
            openButton
            exportButton
        }
        .padding(.trailing, 9)
        .frame(height: 32)
        .background(Color(nsColor: .windowBackgroundColor))
        .font(.system(size: 11))
        .controlSize(.mini)
    }

    private var projectActionsDisabled: Bool {
        editor.busy || recorder.isBusy || showExportOptions.wrappedValue || publishing.wrappedValue != nil
    }

    private func showProjects() {
        guard !projectActionsDisabled else { return }
        recorder.close()
        editor.showProjectBrowser()
    }

    private func newProject() {
        guard !projectActionsDisabled else { return }
        recorder.close()
        editor.newProject()
    }

    private func openProject(_ id: UUID) {
        guard !projectActionsDisabled else { return }
        recorder.close()
        editor.openProject(id)
    }

    private var openButton: some View {
        Button(action: openVideo) {
            Image(systemName: "folder")
        }
        .buttonStyle(CutButtonStyle(iconOnly: true))
        .focusEffectDisabled()
        .accessibilityLabel("Open Video")
        .commandHelp(.openVideo)
        .disabled(projectActionsDisabled)
    }

    private func openVideo() {
        guard !projectActionsDisabled else { return }
        recorder.close()
        editor.choose()
    }

    private func openVideo(_ url: URL) {
        guard !projectActionsDisabled else { return }
        recorder.close()
        editor.open(url)
    }

    private var canOpenPendingPodcast: Bool {
        podcast.pendingDraft != nil && !editor.busy && editor.error == nil && !editor.projectSaveFailed && !recorder.isBusy
            && pendingRecording.wrappedValue == nil && !showExportOptions.wrappedValue && publishing.wrappedValue == nil
    }

    private var recordButton: some View {
        let active = recorder.phase.isRecording
        let paused = recorder.phase.isPaused
        let label = active ? (paused ? "Resume Recording" : "Pause Recording") : "Recording Toolbar"
        return Button {
            if active { recorder.togglePause() }
            else { showRecorder() }
        } label: {
            Image(systemName: active ? (paused ? "play.fill" : "pause.fill") : "record.circle")
        }
        .buttonStyle(CutButtonStyle(iconOnly: true, recording: active && !paused))
        .focusEffectDisabled()
        .accessibilityLabel(label)
        .commandHelp(active ? .pauseRecording : .recorder, label)
        .disabled(active ? !recorder.phase.canTogglePause : !canUseRecorder)
    }

    private var canUseRecorder: Bool {
        recorder.phase.isRecording || (!recorder.isBusy && !editor.busy &&
            !showExportOptions.wrappedValue && publishing.wrappedValue == nil)
    }

    private func showRecorder() {
        guard canUseRecorder else { return }
        if editor.showsProjects, !editor.newProject() { return }
        let pending = pendingRecording
        let placement = recordingPlacement
        recorder.willStart = { [weak editor] in
            placement.wrappedValue = editor?.recordingPlacement()
            // The hidden editor must not decode video or play sound into the recording.
            if let editor, editor.isPlaying { editor.togglePlayback() }
        }
        recorder.completed = { [weak editor] recording in
            guard let editor else { return }
            let target = placement.wrappedValue
            placement.wrappedValue = nil
            if editor.busy { pending.wrappedValue = (recording, target) }
            else { Self.importRecording(recording, at: target, into: editor) }
        }
        recorder.toggle()
    }

    private static func importRecording(_ recording: RecordingResult, at placement: EditorModel.RecordingPlacement?,
                                        into editor: EditorModel) {
        editor.importRecording(recording, at: placement)
        NSApp.activate()
        let windows = NSApp.windows.filter { $0.canBecomeMain && !($0 is NSPanel) }
        (windows.first { $0.identifier?.rawValue.hasPrefix("editor") == true } ?? windows.first)?.makeKeyAndOrderFront(nil)
    }

    private var exportButton: some View {
        Button(action: showExport) {
            HStack(spacing: 5) {
                Image(systemName: "square.and.arrow.up")
                Text("Export").fontWeight(.semibold)
            }
        }
        .buttonStyle(CutButtonStyle())
        .accessibilityLabel("Export")
        .commandHelp(.export)
        .disabled(!editor.canExport || recorder.isBusy)
    }

    private func showExport() {
        guard editor.canExport, !recorder.isBusy, publishing.wrappedValue == nil else { return }
        recorder.close()
        connections.load()
        showExportOptions.wrappedValue = true
    }

    private func startExport() {
        guard let request = exportRequest.wrappedValue else { return }
        exportRequest.wrappedValue = nil
        guard request.project == editor.projectID else { return }
        guard let destination = request.plan.current else {
            editor.export(request.jobs)
            return
        }
        let title = editor.podcastTitle
        let sourceSize = editor.source?.originalOutputDimensions
        let youtube = connections.youtube
        editor.export(request.jobs) { files in
            guard !files.isEmpty else { return }
            publishing.wrappedValue = PublishRequest(project: request.project, plan: request.plan, files: files, youtube: youtube,
                                                     title: title, cover: editor.exportedCovers?.youtube,
                                                     youtubeFile: PublishPlan.youtubeFile(in: files, jobs: request.jobs, sourceSize: sourceSize))
            publishDestination.wrappedValue = destination
        }
    }

    private func finishPublishing() {
        guard var request = publishing.wrappedValue else { return }
        request.plan.advance()
        if let next = request.plan.current {
            publishing.wrappedValue = request
            publishDestination.wrappedValue = next
            return
        }
        publishing.wrappedValue = nil
        if let file = request.spotifyFile {
            NSWorkspace.shared.activateFileViewerSelecting([file])
            NSWorkspace.shared.open(SpotifyEpisode.newEpisode)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(request.files)
        }
    }
}

/// Cut quits with its window, except while the window is hidden for a recording.
@MainActor
private final class CutAppDelegate: NSObject, NSApplicationDelegate {
    weak var editor: EditorModel?
    weak var voice: VoiceStudio?
    weak var recorder: RecordingController?
    private var quitting = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitting { return .terminateLater }
        quitting = true
        if editor?.exportProgress != nil {
            let alert = NSAlert()
            alert.messageText = "Cut is still exporting."
            alert.informativeText = "Quitting stops the export."
            alert.addButton(withTitle: "Keep Exporting")
            alert.addButton(withTitle: "Quit")
            guard alert.runModal() == .alertSecondButtonReturn else {
                quitting = false
                return .terminateCancel
            }
        }
        if let editor, !editor.flushProject(force: !editor.showsProjects) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Cut could not save this project."
            alert.informativeText = editor.error ?? ""
            editor.error = nil
            alert.addButton(withTitle: "Keep Editing")
            alert.addButton(withTitle: "Quit Without Saving")
            guard alert.runModal() == .alertSecondButtonReturn else {
                quitting = false
                return .terminateCancel
            }
        }
        let recording = recorder?.isBusy == true
        guard recording || voice?.work != nil || editor?.hasBackgroundWork == true else { return .terminateNow }
        voice?.cancel()
        // Saving a recording can take a while. The rest only cleans up.
        let limit = Task {
            try? await Task.sleep(for: .seconds(recording ? 120 : 5))
            if !Task.isCancelled { sender.reply(toApplicationShouldTerminate: true) }
        }
        Task {
            if recording { await recorder?.saveBeforeQuitting() }
            await editor?.stopBackgroundWork()
            while voice?.work != nil { try? await Task.sleep(for: .milliseconds(50)) }
            guard !limit.isCancelled else { return }
            limit.cancel()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !RecordingController.hidesEditor
    }
}

private struct ExportOptions: View {
    @Environment(\.dismiss) private var dismiss
    private var selected: State<Set<OutputSize>>
    private var name: State<String>
    private var directory: State<URL>
    private var tags = State<String>(initialValue: "")
    private var choosingFolder = State<Bool>(initialValue: false)
    private var folderError = State<String?>(initialValue: nil)
    private var youtube: State<Bool>
    private var spotify = State(initialValue: true)
    private var settingUp = State<Bool>(initialValue: false)
    @ObservedObject var connections: PublishingConnections
    let sizes: [OutputSize]
    let sourceSize: CGSize?
    let continueExport: ([VideoExportJob], PublishPlan) -> Void

    init(initialSize: OutputSize, sizes: [OutputSize], name: String, directory: URL, sourceSize: CGSize?,
         connections: PublishingConnections,
         continueExport: @escaping ([VideoExportJob], PublishPlan) -> Void) {
        selected = State(initialValue: [initialSize])
        self.name = State(initialValue: name)
        self.directory = State(initialValue: directory)
        self.connections = connections
        youtube = State(initialValue: connections.youtube != nil)
        self.sizes = sizes.filter { $0 != .hd || initialSize == .hd }
        self.sourceSize = sourceSize
        self.continueExport = continueExport
    }

    private var baseName: String {
        let value = name.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.lowercased().hasSuffix(".mp4") ? String(value.dropLast(4)) : value
    }

    private var validName: Bool {
        !baseName.isEmpty && baseName != "." && baseName != ".."
            && baseName.rangeOfCharacter(from: CharacterSet(charactersIn: "/:").union(.controlCharacters)) == nil
    }

    var body: some View {
        Group {
            if settingUp.wrappedValue {
                PublishingSetup(connections: connections) { settingUp.wrappedValue = false }
            } else {
                options
            }
        }
        .onChange(of: connections.youtube?.id) { _, account in
            youtube.wrappedValue = account != nil
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Name")
                    TextField("File name", text: name.projectedValue)
                        .accessibilityLabel("File Name")
                }
                GridRow {
                    Text("Finder Tags")
                    TextField("Separate tags with commas", text: tags.projectedValue)
                        .accessibilityLabel("Finder Tags")
                }
                GridRow {
                    Text("Location")
                    HStack(spacing: 8) {
                        Text(directory.wrappedValue.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(directory.wrappedValue.path)
                        Spacer(minLength: 4)
                        Button("Choose Folder…") { choosingFolder.wrappedValue = true }
                    }
                }
            }
            .textFieldStyle(.roundedBorder)
            if !validName && !name.wrappedValue.isEmpty {
                Text("Enter a file name without slashes or colons.").foregroundStyle(.secondary).font(.caption)
            }
            if let error = folderError.wrappedValue {
                Text(error).foregroundStyle(.red).font(.caption)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                ForEach(sizes) { size in
                    let label = size.menuLabel(for: sourceSize)
                    Toggle(isOn: Binding(get: { selected.wrappedValue.contains(size) }, set: { enabled in
                        if enabled { selected.wrappedValue.insert(size) }
                        else { selected.wrappedValue.remove(size) }
                    })) {
                        HStack(spacing: 8) {
                            Text(label).layoutPriority(1)
                            Spacer(minLength: 0)
                            if let use = size.suggestedUse {
                                Text(use).font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        .lineLimit(1)
                        .contentShape(Rectangle())
                    }
                    .toggleStyle(.checkbox)
                    .accessibilityLabel(size.suggestedUse.map { "\(label), \($0)" } ?? label)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("After Export")
                    Spacer()
                    Button("Connections…") { settingUp.wrappedValue = true }
                }
                HStack(spacing: 16) {
                    Toggle("Save Locally", isOn: .constant(true))
                        .disabled(true)
                        .help("The video is always saved in Location")
                    Toggle("YouTube", isOn: youtube.projectedValue)
                        .disabled(connections.youtube == nil)
                    Toggle("Spotify", isOn: spotify.projectedValue)
                }
                .toggleStyle(.checkbox)
            }
            if connections.youtube == nil {
                Text("Connect YouTube to upload after export.").font(.caption).foregroundStyle(.secondary)
            } else if youtube.wrappedValue, let account = connections.youtube {
                Text("YouTube: \(account.name)").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Export", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected.wrappedValue.isEmpty || !validName)
            }
        }
        .padding(20)
        .frame(width: 480)
        .buttonStyle(CutButtonStyle())
        .fileImporter(isPresented: choosingFolder.projectedValue, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder):
                directory.wrappedValue = folder
                folderError.wrappedValue = nil
            case .failure(let error):
                folderError.wrappedValue = error.localizedDescription
            }
        }
        .fileDialogDefaultDirectory(directory.wrappedValue)
    }

    private func submit() {
        let chosenSizes = sizes.filter(selected.wrappedValue.contains)
        var seen = Set<String>()
        let finderTags = tags.wrappedValue.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        continueExport(VideoExportJob.plan(sizes: chosenSizes, name: baseName, folder: directory.wrappedValue,
                                          tags: finderTags, sourceSize: sourceSize),
                       PublishPlan(youtubeConnected: connections.youtube != nil,
                                   youtube: youtube.wrappedValue, spotify: spotify.wrappedValue))
    }
}

private struct PlaybackReadout: View {
    @ObservedObject var clock: PlaybackClock
    let end: Double

    var body: some View {
        Text(cutClock(clock.time) + " / " + cutClock(end))
    }
}

struct EditorView: View {
    @ObservedObject var editor: EditorModel
    let podcast: PodcastStudio
    let openVideo: (URL) -> Void
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var shortcuts = ShortcutStore.shared
    @StateObject private var library = MusicLibraryModel()
    @FocusState private var focusedTab: EditorModel.InspectorTab?
    @FocusState private var focusedCaptionField: UUID?
    private var editingCaptionID = State<UUID?>(initialValue: nil)
    private var presetName = State<String>(initialValue: "")

    private static let sizeIcons = Dictionary(uniqueKeysWithValues: OutputSize.allCases.map { size in
        let scale = 13 / max(size.dimensions.width, size.dimensions.height)
        let width = size.dimensions.width * scale
        let height = size.dimensions.height * scale
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { bounds in
            let rect = NSRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
            let outline = NSBezierPath(roundedRect: rect, xRadius: 1.5, yRadius: 1.5)
            outline.lineWidth = 1.25
            NSColor.systemGray.setStroke()
            outline.stroke()
            return true
        }
        return (size, image)
    })

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                preview
                Divider()
                inspector.frame(width: 338)
            }
            Divider()
            EditingTimeline(editor: editor)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .background { EditingShortcuts(editor: editor).frame(width: 0, height: 0) }
        .font(.system(size: 12))
        .buttonStyle(CutButtonStyle())
        .onChange(of: editor.isPlaying) { _, playing in
            if playing && editor.musicPreviewID == nil { library.stop() }
        }
    }

    private var playbackControls: some View {
        HStack(spacing: 6) {
            Button(action: editor.togglePlayback) {
                Image(systemName: editor.isPlaying ? "pause.fill" : "play.fill")
            }
            .buttonStyle(CutButtonStyle(iconOnly: true))
            .accessibilityLabel(editor.isPlaying ? "Pause" : "Play")
            .commandHelp(.play)
            .disabled(!editor.canPlay)
            PlaybackReadout(clock: editor.playbackClock, end: editor.playbackEnd)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
            Spacer()
            Menu {
                Button("Fit") { editor.setTimelineZoom(1) }.keyboardShortcut(shortcuts[.zoomFit].keyboardShortcut)
                Button("2×") { editor.setTimelineZoom(2) }
                Button("4×") { editor.setTimelineZoom(4) }
            } label: {
                Text(editor.timelineZoom <= 1.001 ? "Fit"
                     : "\(editor.timelineZoom.formatted(.number.precision(.fractionLength(0...1))))×")
            }
            .accessibilityLabel("Timeline Zoom")
            .commandHelp(.zoomFit, "Timeline Zoom, Fit")
            .fixedSize()
            .disabled(editor.timelineExtent <= 0)
        }
        .controlSize(.small)
    }

    private var audioControls: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let selected = editor.selectedMusicClip {
                HStack(spacing: 8) {
                    Text("Volume")
                    Spacer()
                    Slider(value: Binding(get: { editor.selectedMusicClip?.volume ?? 0.2 },
                                          set: editor.setSelectedMusicVolume), in: 0...1) { editing in
                        editor.setContinuousEdit(.musicVolume, editing: editing)
                    }
                        .frame(width: 93)
                        .accessibilityLabel("Selected clip volume")
                        .accessibilityValue(selected.volume.formatted(.percent))
                        .disabled(editor.busy)
                        .onDisappear { editor.setContinuousEdit(.musicVolume, editing: false) }
                    Text(selected.volume.formatted(.percent))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, alignment: .trailing)
                }
                Divider()
            }
            MusicLibraryView(editor: editor, library: library)
                .frame(maxHeight: .infinity)
        }
        .controlSize(.small)
    }

    private var preview: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                ZStack {
                    Color(white: 0.055)
                    if editor.source != nil && (editor.duration > 0 || editor.isPreviewingRecording) {
                        let dimensions = editor.previewDimensions
                        let scale = min(geometry.size.width / dimensions.width,
                                        geometry.size.height / dimensions.height)
                        PlayerSurface(player: editor.player)
                            .frame(width: dimensions.width * scale, height: dimensions.height * scale)
                            .accessibilityLabel("Video Preview")
                            .overlay {
                                if editor.podcast != nil, !editor.isPreviewingRecording, !editor.busy { PodcastAvatarHandle(editor: editor) }
                            }
                    } else if editor.source != nil {
                        Text("Empty timeline").foregroundStyle(.white.opacity(0.72))
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "film")
                                .font(.system(size: 29, weight: .light))
                                .foregroundStyle(.white.opacity(0.68))
                                .accessibilityHidden(true)
                            Text("Drop a video here")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.white)
                            HStack(spacing: 8) {
                                Button("Choose File…", action: editor.choose)
                                    .commandHelp(.openVideo)
                                PodcastButton(studio: podcast) { Text("Podcast…") }
                                    .commandHelp(.podcast, "Make a video from a voice recording")
                            }
                            .controlSize(.small)
                            .disabled(editor.busy)
                        }
                    }
                    if editor.hoveringDrop {
                        Rectangle()
                            .strokeBorder(.secondary, style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                            .allowsHitTesting(false)
                    }
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $editor.hoveringDrop) { providers in
                guard !editor.busy, let provider = providers.first else { return false }
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.isFileURL else { return }
                    Task { @MainActor in
                        let type = UTType(filenameExtension: url.pathExtension)
                        if type?.conforms(to: .image) == true, editor.podcast != nil {
                            editor.setPicture(url)
                        } else if type?.conforms(to: .audio) == true {
                            podcast.use(url)
                            openWindow(id: "podcast")
                        } else {
                            openVideo(url)
                        }
                    }
                }
                return true
            }
        }
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 0) {
            inspectorTabs.padding(.bottom, 11)

            tabControls.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            if editor.busy || !editor.exportedFiles.isEmpty {
                Divider().padding(.top, 8)
                statusBar
            }
        }
        .padding([.top, .horizontal], 14)
        .padding(.bottom, 4)
    }

    private var inspectorTabs: some View {
        HStack(spacing: 2) {
            ForEach(EditorModel.InspectorTab.allCases, id: \.self) { tab in
                let selected = editor.inspectorTab == tab
                Button { editor.inspectorTab = tab } label: {
                    Text(tab.label)
                        .frame(maxWidth: .infinity)
                        .frame(height: 21)
                        .background(Color.primary.opacity(selected ? 0.17 : focusedTab == tab ? 0.09 : 0),
                                    in: RoundedRectangle(cornerRadius: 4))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .focused($focusedTab, equals: tab)
                .onKeyPress(.return) {
                    editor.inspectorTab = tab
                    return .handled
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .command(tab.command)
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Editing Tabs")
    }

    @ViewBuilder private var tabControls: some View {
        switch editor.inspectorTab {
        case .video: videoControls
        case .audio: audioControls
        case .captions: captionControls
        case .filters: filterControls
        case .presets: presetControls
        }
    }

    private var presetControls: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                TextField("Preset name", text: presetName.projectedValue)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(savePreset)
                Button("Save Preset", action: savePreset)
                    .disabled(editor.busy || editor.duration <= 0 || presetName.wrappedValue
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if editor.presets.isEmpty {
                Text("No saved presets.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(editor.presets) { preset in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(preset.name).fontWeight(.medium).lineLimit(1)
                                    Text("\(preset.settings.size.label) · \(preset.settings.filter.label)")
                                        .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 6)
                                Button("Apply") { editor.applyPreset(preset) }
                                    .accessibilityLabel("Apply \(preset.name)")
                                    .disabled(editor.busy || editor.duration <= 0)
                            }
                            .frame(minHeight: 38)
                        }
                    }
                }
            }
        }
        .controlSize(.small)
    }

    private func savePreset() {
        if editor.savePreset(named: presetName.wrappedValue) { presetName.wrappedValue = "" }
    }

    private var filterControls: some View {
        Picker("Color Filter", selection: Binding(get: { editor.videoFilter }, set: editor.setVideoFilter)) {
            ForEach(VideoFilter.allCases) { filter in
                Text(filter.label).tag(filter)
            }
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
        .controlSize(.small)
        .disabled(editor.busy || editor.duration <= 0)
    }

    private var videoControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            playbackControls
            Divider().padding(.bottom, 4)
            // Scrolls in a low window, so these controls never push the title bar out of it.
            ScrollView {
                VStack(spacing: 9) {
                    HStack {
                        Text("Size")
                        Spacer()
                        sizeButtons
                    }
                    HStack {
                        Text("Framing")
                        Spacer()
                        CutSegments(title: "Framing", items: [
                            .init(value: .fill, label: Framing.fill.label, command: .fill),
                            .init(value: .fit, label: Framing.fit.label, command: .fit),
                        ], selection: $editor.framing)
                    }
                    Divider().padding(.vertical, 1)
                    HStack {
                        Button("Trim Pauses", action: editor.cutPauses)
                            .commandHelp(.trimPauses, "Remove silences longer than the selected duration")
                            .disabled(!editor.canTrimPauses)
                        Spacer()
                        Picker("Minimum Pause", selection: $editor.minimumPause) {
                            Text("0.45 s").tag(0.45)
                            Text("0.65 s").tag(0.65)
                            Text("1 s").tag(1.0)
                            Text("1.5 s").tag(1.5)
                            Text("2 s").tag(2.0)
                        }
                        .labelsHidden()
                        .fixedSize()
                        .help("Minimum pause duration")
                    }
                    if editor.podcast != nil { PodcastControls(editor: editor) }
                    if let message = editor.pauseCutMessage {
                        Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .controlSize(.small)
                .disabled(editor.busy)
                .padding([.horizontal, .bottom], 1)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var sizeButtons: some View {
        let sizes = editor.outputSizes
        let compact = sizes.count > 5
        let originalSize = editor.source?.originalOutputDimensions
        return HStack(spacing: 4) {
            ForEach(sizes) { size in
                let active = editor.size == size
                let label = size.menuLabel(for: originalSize)
                Button { editor.size = size } label: {
                    HStack(spacing: 3) {
                        if size == .original {
                            let dimensions = size.dimensions(for: originalSize)
                            let scale = 13 / max(dimensions.width, dimensions.height)
                            RoundedRectangle(cornerRadius: 1.5)
                                .strokeBorder(Color(nsColor: .systemGray), lineWidth: 1.25)
                                .frame(width: dimensions.width * scale, height: dimensions.height * scale)
                                .frame(width: 13, height: 13)
                        } else if let icon = Self.sizeIcons[size] {
                            Image(nsImage: icon)
                        }
                        Text(compact && size == .original ? "Orig." : size.shortLabel)
                            .font(.system(size: 9, weight: active ? .semibold : .regular))
                    }
                    .foregroundStyle(active ? Color.primary : Color.secondary)
                    .frame(width: compact ? 41 : size == .original ? 53 : 47, height: 23)
                    .background {
                        RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(active ? 0.17 : 0.045))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .accessibilityLabel(label)
                .accessibilityValue(active ? "Selected" : "")
                .command(CutCommand(size), help: size.suggestedUse.map { "\(label)\n\($0)" } ?? label)
            }
        }
    }

    private var captionControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Spacer(minLength: 0)
                if editor.isFindingCaptions && !editor.visibleCaptions.isEmpty {
                    ProgressView().controlSize(.mini)
                }
                if editor.canGenerateCaptions {
                    Button("Generate Captions", action: editor.generateCaptions)
                        .controlSize(.small)
                }
                if editor.captionsApplied {
                    Button("Remove Captions", action: editor.removeCaptions)
                        .controlSize(.small)
                        .disabled(editor.busy)
                        .help("Take all captions off the preview and the export. The words stay in the list.")
                } else if !editor.canGenerateCaptions || editor.canApplyCaptions {
                    Button("Apply Captions", action: editor.applyCaptions)
                        .controlSize(.small)
                        .disabled(!editor.canApplyCaptions)
                        .help("Show captions in preview and burn them into the export")
                }
            }
            HStack {
                Text("Style")
                Spacer()
                Picker("Caption Style", selection: $editor.captionStyle) {
                    ForEach(SubtitleStyle.allCases) { style in Text(style.label).tag(style) }
                }
                .labelsHidden()
                .controlSize(.small)
            .tint(.primary)
            .fixedSize()
                .disabled(editor.busy)
            }
            captions.frame(maxHeight: .infinity)
        }
    }

    @ViewBuilder private var captions: some View {
        let rows = editor.visibleCaptions
        if rows.isEmpty {
            VStack {
                Spacer()
                HStack(spacing: 6) {
                    if editor.isFindingCaptions { ProgressView().controlSize(.mini) }
                    let placeholder = editor.source == nil ? "Open a video to generate Vietnamese captions."
                        : editor.canGenerateCaptions ? "Generate Vietnamese captions from the timeline."
                        : "No captions in the remaining clips."
                    Text(editor.captionMessage ?? placeholder)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                }
                .padding(.horizontal, 8)
                Spacer()
            }.frame(maxWidth: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(rows) { caption in captionRow(caption) }
                }
                .padding(4)
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.quaternary) }
        }
    }

    private func captionRow(_ caption: Caption) -> some View {
        let selected = editor.selectedCaptionIDs.contains(caption.id)
        return HStack(spacing: 6) {
            Button { editor.selectCaption(caption, extending: shiftPressed) } label: {
                Text(cutClock(editor.captionTime(caption)))
                    .monospacedDigit().font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Select \(caption.text) at \(cutClock(editor.captionTime(caption)))")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help("Select a caption. Shift-click to select a range")
            captionWord(caption, selected: selected)
            Button { editor.deleteCaptions([caption.id]) } label: {
                Image(systemName: "trash").font(.system(size: 10)).frame(width: 14, height: 14)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cut clip at \(caption.text)")
            .help("Cut the video and audio for this word")
            .disabled(editor.busy)
        }
        .padding(.horizontal, 5)
        .frame(minHeight: 24)
        .background(selected ? Color.primary.opacity(0.085) : .clear,
                    in: RoundedRectangle(cornerRadius: 4))
    }

    @ViewBuilder private func captionWord(_ caption: Caption, selected: Bool) -> some View {
        if editingCaptionID.wrappedValue == caption.id {
            TextField("Edit Word", text: Binding(get: { caption.text }, set: { editor.updateText($0, of: caption.id) }))
                .textFieldStyle(.plain)
                .padding(.vertical, 4)
                .focused($focusedCaptionField, equals: caption.id)
                .task { focusedCaptionField = caption.id }
                .onChange(of: focusedCaptionField) { previous, current in
                    if previous == caption.id && current != caption.id { editingCaptionID.wrappedValue = nil }
                }
                .onSubmit {
                    editor.finishEditing(caption.id)
                    editingCaptionID.wrappedValue = nil
                }
                .onExitCommand { editingCaptionID.wrappedValue = nil }
                .disabled(editor.busy)
        } else {
            Button { editor.selectCaption(caption, extending: shiftPressed) } label: {
                Text(caption.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityAction(named: Text("Edit Caption")) { editCaption(caption) }
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                if !shiftPressed { editCaption(caption) }
            })
            .help("Click to select. Double-click to edit")
            .disabled(editor.busy)
        }
    }

    private var shiftPressed: Bool {
        (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.shift)
    }

    private func editCaption(_ caption: Caption) {
        guard !editor.busy else { return }
        editor.selectCaption(caption, extending: false)
        editingCaptionID.wrappedValue = caption.id
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if editor.busy && editor.exportProgress == nil {
                ProgressView().controlSize(.mini)
            }
            Text(editor.status).lineLimit(1)
            Spacer()
            if let progress = editor.exportProgress {
                ProgressView(value: progress)
                    .frame(width: 96)
                    .controlSize(.small)
                    .accessibilityLabel("Export Progress")
                Text(progress.formatted(.percent.precision(.fractionLength(0))))
                    .monospacedDigit()
                    .frame(minWidth: 32, alignment: .trailing)
                Button(action: editor.cancelExport) { Image(systemName: "xmark") }
                    .buttonStyle(CutButtonStyle(iconOnly: true))
                    .focusEffectDisabled()
                    .accessibilityLabel("Cancel export")
                    .help("Cancel export")
            } else if !editor.exportedFiles.isEmpty {
                Button("Show in Finder", action: editor.revealExport).controlSize(.mini)
            }
        }
        .foregroundStyle(.secondary)
        .font(.system(size: 10))
        .frame(height: 28)
    }
}

private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        view.layer = layer
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
}

private extension EditorModel.InspectorTab {
    var command: CutCommand {
        switch self {
        case .video: .videoTab
        case .audio: .audioTab
        case .captions: .captionsTab
        case .filters: .filtersTab
        case .presets: .presetsTab
        }
    }
}
