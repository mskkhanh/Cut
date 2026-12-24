import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class VoiceStudio: NSObject, ObservableObject, AVAudioPlayerDelegate {
    enum Work: Equatable {
        case installing, listening, reading
    }

    /// Between 15 and 20 seconds of speech, which is as much as Cut uses.
    static let passage = "Chào mọi người. Hôm nay mình chia sẻ một chuyện rất thật. Hồi trước mình cũng hay trì hoãn, "
        + "việc khó là cứ để đó hoài. Sau này mình đổi cách làm, mỗi sáng chỉ chọn đúng một việc quan trọng nhất, "
        + "rồi làm liền trong hai mươi lăm phút. Mọi người thử xem, có dễ hơn không?"

    @Published private(set) var installed = false
    @Published private(set) var voices: [ClonedVoice] = []
    @Published private(set) var readings: [URL] = []
    @Published private(set) var work: Work?
    @Published private(set) var progress = 0.0
    /// When the first progress arrived. Loading the voice before that takes a few seconds.
    private var progressStart: Date?

    /// Seconds until the work is done, once there is enough to judge by.
    var remaining: Double? {
        guard let progressStart, progress > 0, progress < 1 else { return nil }
        let elapsed = Date().timeIntervalSince(progressStart)
        return elapsed < 10 ? nil : elapsed * (1 - progress) / progress
    }
    /// The file in the player, playing or paused.
    @Published private(set) var playing: URL?
    @Published private(set) var paused = false
    @Published private(set) var recordingStart: Date?
    @Published var addingVoice = false
    @Published var voiceName = ""
    @Published private(set) var draft: VoiceDraft?
    @Published var words = ""
    @Published var error: String?
    @Published var selected = UserDefaults.standard.string(forKey: "voice") ?? "" {
        didSet { UserDefaults.standard.set(selected, forKey: "voice") }
    }

    private let store: VoiceStore
    private var task: Task<Void, Never>?
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?

    init(store: VoiceStore = .local) {
        self.store = store
        super.init()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            VoiceProcess.stopAll()
        }
    }

    var voice: ClonedVoice? { voices.first { $0.id == selected } }
    var recordsVoice: Bool { recordingStart != nil }
    var showsNewVoice: Bool { addingVoice || voices.isEmpty }

    func load() {
        installed = store.hasEngine
        voices = store.voices()
        readings = store.readings()
        if voice == nil, let first = voices.first { selected = first.id }
    }

    private func perform(_ work: Work, _ action: @escaping @MainActor () async throws -> Void) {
        guard self.work == nil else { return }
        self.work = work
        progress = 0
        progressStart = nil
        error = nil
        task = Task {
            do {
                try await action()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            self.work = nil
            load()
        }
    }

    private var report: @Sendable (Double) -> Void {
        { [weak self] value in
            Task { @MainActor in
                // A piece that is read again must not move the bar back.
                guard let self, value > self.progress else { return }
                if self.progressStart == nil { self.progressStart = Date() }
                self.progress = value
            }
        }
    }

    func cancel() { task?.cancel() }

    func install() {
        perform(.installing) { [store, report] in try await store.install(progress: report) }
    }

    func read(_ text: String, format: VoiceFormat) {
        guard let voice else { return }
        stopPlaying()
        perform(.reading) { [store, report] in
            let file = try await store.read(text, with: voice, format: format, progress: report)
            self.play(file)
        }
    }

    // MARK: New voice

    func toggleRecording() {
        if recordsVoice { finishRecording() } else { Task { await startRecording() } }
    }

    private func startRecording() async {
        guard work == nil, !recordsVoice else { return }
        stopPlaying()
        error = nil
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            error = "Allow Cut in System Settings → Privacy & Security → Microphone, then try again."
            return
        }
        guard !recordsVoice else { return }
        do {
            let file = URL.temporaryDirectory.appendingPathComponent("Cut-voice-\(UUID().uuidString).wav")
            let recorder = try AVAudioRecorder(url: file, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
            ])
            guard recorder.record() else { throw CutError.message("Cut could not start the microphone.") }
            self.recorder = recorder
            recordingStart = .now
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func finishRecording() {
        guard let recorder else { return }
        recorder.stop()
        self.recorder = nil
        recordingStart = nil
        addVoice(from: recorder.url, temporary: true)
    }

    func cancelNewVoice() {
        discardDraft()
        if let recorder {
            recorder.stop()
            recorder.deleteRecording()
            self.recorder = nil
            recordingStart = nil
        }
        addingVoice = false
        error = nil
    }

    func chooseSample() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie]
        panel.message = "Choose 15 seconds or more of clear speech from one person."
        guard panel.runModal() == .OK, let file = panel.url else { return }
        addVoice(from: file, temporary: false)
    }

    private func addVoice(from file: URL, temporary: Bool) {
        perform(.listening) { [store] in
            defer { if temporary { try? FileManager.default.removeItem(at: file) } }
            let draft = try await store.prepareSample(from: file)
            self.draft = draft
            self.words = draft.words
        }
    }

    func saveVoice() {
        guard let draft, work == nil else { return }
        stopPlaying()
        let typed = voiceName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            selected = try store.save(draft, named: typed.isEmpty ? "My Voice" : typed, words: words).id
            self.draft = nil
            addingVoice = false
            voiceName = ""
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        load()
    }

    func discardDraft() {
        guard let draft else { return }
        stopPlaying()
        store.discard(draft)
        self.draft = nil
    }

    func removeVoice() {
        guard let voice, work == nil else { return }
        do { try store.trash(voice) } catch { self.error = error.localizedDescription }
        load()
    }

    // MARK: Readings

    func togglePlaying(_ file: URL) {
        guard playing == file, let player else { return play(file) }
        if paused { player.play() } else { player.pause() }
        paused.toggle()
    }

    func isPlaying(_ file: URL) -> Bool { playing == file && !paused }

    var length: Double { player?.duration ?? 0 }

    var position: Double {
        get { player?.currentTime ?? 0 }
        set {
            objectWillChange.send()
            // The very end would finish the file while the slider is still held.
            player?.currentTime = min(max(0, newValue), max(0, length - 0.05))
        }
    }

    private func play(_ file: URL) {
        do {
            let player = try AVAudioPlayer(contentsOf: file)
            player.delegate = self
            player.play()
            self.player = player
            playing = file
            paused = false
        } catch {
            self.error = error.localizedDescription
        }
    }

    func stopPlaying() {
        player?.stop()
        player = nil
        playing = nil
        paused = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor in
            // The file stays open at its start, ready to play again.
            if let current = self.player, ObjectIdentifier(current) == finished { paused = true }
        }
    }

    func trash(_ file: URL) {
        if playing == file { stopPlaying() }
        do { try FileManager.default.trashItem(at: file, resultingItemURL: nil) } catch { self.error = error.localizedDescription }
        load()
    }

    func openFolder() {
        try? FileManager.default.createDirectory(at: store.output, withIntermediateDirectories: true)
        NSWorkspace.shared.open(store.output)
    }
}

struct VoiceView: View {
    @ObservedObject var studio: VoiceStudio
    @ObservedObject var editor: EditorModel
    let podcast: PodcastStudio
    @AppStorage("voiceText") private var text = ""
    @AppStorage("voiceFormat") private var format = VoiceFormat.mp3

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !studio.installed {
                setup
            } else if studio.showsNewVoice {
                newVoice
            } else {
                reader
            }
            if let error = studio.error {
                Text(error).font(.system(size: 11)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(minWidth: 460, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .font(.system(size: 12))
        .controlSize(.small)
        .tint(.gray)
        .onAppear(perform: studio.load)
        .onDisappear {
            studio.stopPlaying()
            if studio.recordsVoice || studio.draft != nil { studio.cancelNewVoice() }
        }
    }

    private var setup: some View {
        VStack(spacing: 12) {
            Text("Read text in your own voice").font(.system(size: 15, weight: .semibold))
            Text("Download the voice engine once (about 3.3 GB). After that, everything stays on this Mac.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if studio.work == .installing {
                activity(studio.progress < 1 ? "Downloading…" : "Installing…").frame(maxWidth: 280)
            } else {
                Button("Download", action: studio.install)
                    .buttonStyle(CutButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var newVoice: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("New Voice").font(.system(size: 13, weight: .semibold))
                Spacer()
                if !studio.voices.isEmpty {
                    icon("xmark", "Cancel", action: studio.cancelNewVoice)
                        .keyboardShortcut(.cancelAction)
                        .disabled(studio.work != nil)
                }
            }
            if let draft = studio.draft { check(draft) } else { record }
        }
    }

    private func check(_ draft: VoiceDraft) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Correct any word that differs from the recording:").foregroundStyle(.secondary)
            TextEditor(text: $studio.words)
                .font(.system(size: 15))
                .lineSpacing(4)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("Words in the recording")
                .frame(minHeight: 120, maxHeight: 220)
            HStack(spacing: 8) {
                icon(studio.isPlaying(draft.sample) ? "pause.fill" : "play.fill", "Play or Pause the Recording") {
                    studio.togglePlaying(draft.sample)
                }
                TextField("Voice name", text: $studio.voiceName, prompt: Text("My Voice"))
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                Spacer()
                Button("Try Again", action: studio.discardDraft)
                    .buttonStyle(CutButtonStyle())
                    .help("Record or choose another sample")
                Button("Save Voice", action: studio.saveVoice)
                    .buttonStyle(CutButtonStyle())
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Save this voice (⌘↩)")
                    .disabled(studio.words.allSatisfy(\.isWhitespace))
            }
        }
    }

    private var record: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Record in a quiet room and read this at your normal pace:").foregroundStyle(.secondary)
            Text(VoiceStudio.passage)
                .font(.system(size: 17))
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            if studio.work == .listening {
                activity("Listening to the recording…", showsBar: false)
            } else {
                HStack(spacing: 8) {
                    Button(action: studio.toggleRecording) {
                        if let start = studio.recordingStart {
                            HStack(spacing: 5) {
                                Image(systemName: "stop.fill")
                                Text("Stop")
                                Text(start, style: .timer).monospacedDigit()
                            }
                        } else {
                            Label("Record", systemImage: "mic.fill")
                        }
                    }
                    .buttonStyle(CutButtonStyle(recording: studio.recordsVoice))
                    .keyboardShortcut("r", modifiers: .command)
                    .help("Record or stop (⌘R)")
                    Button("Choose File…", action: studio.chooseSample)
                        .buttonStyle(CutButtonStyle())
                        .help("Use speech from an audio or video file")
                        .disabled(studio.recordsVoice)
                }
            }
            Text("Clone only your own voice, or a voice you have permission to use.")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder private var reader: some View {
        HStack(spacing: 8) {
            Picker("Voice", selection: $studio.selected) {
                ForEach(studio.voices) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .fixedSize()
            icon("plus", "New Voice") { studio.addingVoice = true }
            icon("trash", "Move This Voice to the Trash", action: studio.removeVoice)
            Spacer()
            Picker("Format", selection: $format) {
                ForEach(VoiceFormat.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help("File format")
        }
        .disabled(studio.work != nil)
        TextEditor(text: $text)
            .font(.system(size: 14))
            .lineSpacing(3)
            .scrollContentBackground(.hidden)
            .padding(8)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Type or paste the text to read")
                        .font(.system(size: 14)).foregroundStyle(.tertiary)
                        .padding(.leading, 13).padding(.top, 8)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel("Text to read")
            .frame(minHeight: 150)
        if studio.work == .reading {
            activity(studio.progress > 0 ? "Reading…" : "Loading voice…")
        } else {
            HStack {
                Button { studio.read(text, format: format) } label: {
                    Label("Create Audio", systemImage: "waveform")
                }
                .buttonStyle(CutButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .help("Read the text into an audio file (⌘↩). Closing heavy apps makes this faster.")
                .disabled(text.allSatisfy(\.isWhitespace) || studio.voice == nil)
                Spacer()
                icon("folder", "Open Cut Voice in Finder", action: studio.openFolder)
            }
        }
        if !studio.readings.isEmpty {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(studio.readings, id: \.self) { row($0) }
                }
            }
            .frame(height: min(CGFloat(studio.readings.count) * 36 + (openReading ? 28 : 0), 176))
        }
    }

    private var openReading: Bool { studio.playing.map(studio.readings.contains) ?? false }

    private func row(_ file: URL) -> some View {
        let open = studio.playing == file, playing = studio.isPlaying(file)
        let name = file.lastPathComponent
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                icon(playing ? "pause.fill" : "play.fill", playing ? "Pause" : "Play") { studio.togglePlaying(file) }
                Text(name).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                    .onDrag { NSItemProvider(contentsOf: file) ?? NSItemProvider() }
                if editor.duration > 0 {
                    icon("plus", "Add to the timeline at the playhead") {
                        Task {
                            do { try await editor.addVoice(file) } catch { studio.error = error.localizedDescription }
                        }
                    }
                    .disabled(editor.busy)
                }
                PodcastButton(studio: podcast, audio: file) { Image(systemName: "person.wave.2").font(.system(size: 10)) }
                    .buttonStyle(CutButtonStyle(iconOnly: true))
                    .accessibilityLabel("Make a Video Podcast")
                    .help("Make a video podcast")
                icon("magnifyingglass", "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                icon("trash", "Move to Trash") { studio.trash(file) }
            }
            .frame(minHeight: 32)
            if open { scrubber.frame(height: 28, alignment: .top) }
        }
        .padding(.horizontal, 7)
        .background(Color.primary.opacity(open ? 0.085 : 0.03), in: RoundedRectangle(cornerRadius: 6))
    }

    private var scrubber: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: studio.paused)) { _ in
            HStack(spacing: 8) {
                Text(time(studio.position))
                Slider(value: Binding { studio.position } set: { studio.position = $0 }, in: 0...max(studio.length, 0.1))
                    .controlSize(.mini)
                    .accessibilityLabel("Position")
                    .accessibilityValue(time(studio.position))
                Text(time(studio.length))
            }
            .font(.system(size: 10).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
        }
    }

    private func time(_ seconds: Double) -> String {
        Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: .minuteSecond))
    }

    private func activity(_ label: String, showsBar: Bool = true) -> some View {
        HStack(spacing: 8) {
            if showsBar {
                Text(label).foregroundStyle(.secondary)
                ProgressView(value: min(1, studio.progress)).accessibilityLabel(label)
                Text(min(1, studio.progress).formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down)))
                    .monospacedDigit()
                if let remaining = studio.remaining {
                    Text(remaining < 60 ? "<1 min left" : "\(Int((remaining / 60).rounded(.up))) min left")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            } else {
                ProgressView().controlSize(.small)
                Text(label).foregroundStyle(.secondary)
            }
            icon("xmark", "Cancel", action: studio.cancel).keyboardShortcut(.cancelAction)
        }
        .frame(height: 24)
    }

    private func icon(_ name: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).font(.system(size: 10)) }
            .buttonStyle(CutButtonStyle(iconOnly: true))
            .accessibilityLabel(label)
            .help(label)
    }
}

/// Opens the Voice window from the title bar or the menu.
struct VoiceButton<Label: View>: View {
    @Environment(\.openWindow) private var openWindow
    @ViewBuilder let label: Label

    var body: some View {
        Button { openWindow(id: "voice") } label: { label }
    }
}
