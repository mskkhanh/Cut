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
    var windowIsOpen = false

    init(store: VoiceStore = .local) {
        self.store = store
        super.init()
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
            self.task = nil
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

    /// Words to look at before the text is read, and what to write for each of them.
    @Published private(set) var review: [TextProblem] = []
    @Published var changes: [String: String] = [:]
    private lazy var proofreader = Bundle.main.resourceURL.flatMap {
        try? VietnameseProofreader(dictionary: $0.appendingPathComponent("vi.dic"))
    }

    /// Reads the text at once when it has no stuck or misspelled words. Otherwise it shows them first.
    func check(_ text: String, format: VoiceFormat, pace: VoicePace) {
        guard work == nil, voice != nil else { return }
        let checker = NSSpellChecker.shared
        show(proofreader?.problems(in: text) { word in
            checker.checkSpelling(of: word, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).length == 0
        } ?? [])
        if review.isEmpty { read(text, format: format, pace: pace) }
    }

    func show(_ problems: [TextProblem]) {
        review = problems
        changes = Dictionary(uniqueKeysWithValues: problems.map { ($0.word, $0.sure ? $0.choices[0] : $0.word) })
    }

    func endReview() {
        if !review.isEmpty { show([]) }
    }

    func read(_ text: String, format: VoiceFormat, pace: VoicePace) {
        guard let voice else { return }
        stopPlaying()
        perform(.reading) { [store, report] in
            let file = try await store.read(text, with: voice, format: format, pace: pace, progress: report)
            if self.windowIsOpen, !Task.isCancelled { self.play(file) }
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
    static let initialSize = CGSize(width: 1040, height: 720)
    static let minimumSize = CGSize(width: 820, height: 520)

    @ObservedObject var studio: VoiceStudio
    @ObservedObject var editor: EditorModel
    let podcast: PodcastStudio
    @AppStorage("voiceText") private var text = ""
    @AppStorage("voiceFormat") private var format = VoiceFormat.mp3
    @AppStorage("voicePace") private var pace = VoicePace.podcast
    @AppStorage(VoiceTextSize.key) private var savedTextSize = VoiceTextSize.standard
    @AppStorage("voiceFilesWidth") private var savedFilesWidth = 280.0
    @GestureState private var filesDrag: CGFloat = 0

    private var showsReader: Bool { studio.installed && !studio.showsNewVoice }
    private var textSize: Int { VoiceTextSize.restored(savedTextSize) }
    private var filesWidth: CGFloat { clampedFilesWidth(savedFilesWidth + filesDrag) }

    var body: some View {
        Group {
            if showsReader {
                HStack(spacing: 0) {
                    files.frame(width: filesWidth)
                    filesDivider
                    reader
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if studio.installed { newVoice } else { setup }
                    errorMessage
                }
                .frame(maxWidth: 550)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .frame(minWidth: Self.minimumSize.width, maxWidth: .infinity,
               minHeight: Self.minimumSize.height, maxHeight: .infinity)
        .background {
            VoiceWindowInput(changeTextSize: showsReader ? changeTextSize : nil)
                .accessibilityHidden(true)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
        .font(.system(size: 12))
        .controlSize(.small)
        .tint(.gray)
        .onAppear {
            studio.windowIsOpen = true
            studio.load()
        }
        .onDisappear {
            studio.windowIsOpen = false
            studio.stopPlaying()
            if studio.recordsVoice || studio.draft != nil { studio.cancelNewVoice() }
        }
    }

    @ViewBuilder private var errorMessage: some View {
        if let error = studio.error {
            Text(error).font(.system(size: 11)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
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
        .frame(maxWidth: .infinity)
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

    private var files: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Audio Files").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                Spacer()
                icon("folder", "Open Cut Voice in Finder", action: studio.openFolder)
            }
            if studio.readings.isEmpty {
                Text("Audio you create appears here.").foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(studio.readings, id: \.self) { row($0) }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private var filesDivider: some View {
        Rectangle().fill(.primary.opacity(0.13)).frame(width: 1)
            .frame(width: 20)
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($filesDrag) { value, drag, _ in drag = value.translation.width }
                .onEnded { savedFilesWidth = clampedFilesWidth(savedFilesWidth + $0.translation.width) })
            .focusable()
            .onKeyPress(.leftArrow) {
                adjustFilesWidth(by: -10)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                adjustFilesWidth(by: 10)
                return .handled
            }
            .accessibilityLabel("Audio Files Width")
            .accessibilityValue("\(Int(filesWidth)) points")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: adjustFilesWidth(by: 10)
                case .decrement: adjustFilesWidth(by: -10)
                @unknown default: break
                }
            }
            .help("Drag or use the arrow keys to resize Audio Files")
    }

    private func clampedFilesWidth(_ width: CGFloat) -> CGFloat { min(max(width, 230), 380) }

    private func adjustFilesWidth(by change: CGFloat) {
        savedFilesWidth = clampedFilesWidth(savedFilesWidth + change)
    }

    private var reader: some View {
        VStack(alignment: .leading, spacing: 12) {
            readerControls
            writingArea
            if !studio.review.isEmpty {
                review
            } else if studio.work == .reading {
                activity(studio.progress > 0 ? "Reading…" : "Loading voice…")
            } else {
                Button { studio.check(text, format: format, pace: pace) } label: {
                    Label("Create Audio", systemImage: "waveform")
                }
                .buttonStyle(CutButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .help("Read the text into an audio file (⌘↩). Closing heavy apps makes this faster.")
                .disabled(text.allSatisfy(\.isWhitespace) || studio.voice == nil)
            }
            errorMessage
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var readerControls: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Picker("Voice", selection: $studio.selected) {
                    ForEach(studio.voices) { Text($0.name).lineLimit(1).tag($0.id) }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
                .help(studio.voice?.name ?? "Voice")
                icon("plus", "New Voice") { studio.addingVoice = true }
                icon("trash", "Move This Voice to the Trash", action: studio.removeVoice)
            }
            .disabled(studio.work != nil)
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                icon("textformat.size.smaller", "Smaller Text", help: "Smaller Text (⌘−)") { changeTextSize(.smaller) }
                    .disabled(textSize == VoiceTextSize.limits.lowerBound)
                icon("textformat.size.larger", "Larger Text", help: "Larger Text (⌘+). Reset with ⌘0") { changeTextSize(.larger) }
                    .disabled(textSize == VoiceTextSize.limits.upperBound)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Text Size")
            .accessibilityValue("\(textSize) points")
            Picker("Pace", selection: $pace) {
                ForEach(VoicePace.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help("Podcast reads a little slower, with longer pauses")
            .disabled(studio.work != nil)
            Picker("Format", selection: $format) {
                ForEach(VoiceFormat.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help("File format")
            .disabled(studio.work != nil)
        }
    }

    private func changeTextSize(_ change: VoiceTextSize.Change) {
        let next = VoiceTextSize.changed(savedTextSize, by: change)
        if next != savedTextSize { savedTextSize = next }
    }

    private var writingArea: some View {
        let size = CGFloat(textSize)
        return GeometryReader { geometry in
            // About 75 characters at an average glyph width of half an em.
            let inset = CGSize(width: max(20, (geometry.size.width - size * 37.5) / 2), height: 16)
            VoiceTextEditor(text: $text, size: size, inset: inset)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Type or paste the text to read")
                            .font(.system(size: size)).foregroundStyle(.tertiary)
                            .padding(.horizontal, inset.width).padding(.top, inset.height)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
        .frame(minHeight: 150, maxHeight: .infinity)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .onChange(of: text) { studio.endReview() }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(studio.review.count == 1 ? "Check 1 word before reading" : "Check \(studio.review.count) words before reading")
                .fontWeight(.semibold)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(studio.review) { problem in
                        HStack(spacing: 8) {
                            (Text(problem.before).foregroundColor(.secondary)
                                + Text(problem.word).fontWeight(.semibold).underline()
                                + Text(problem.after).foregroundColor(.secondary))
                                .lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Picker("Replace \(problem.word)", selection: Binding {
                                studio.changes[problem.word] ?? problem.word
                            } set: { studio.changes[problem.word] = $0 }) {
                                ForEach(problem.choices, id: \.self) { Text($0).tag($0) }
                                Divider()
                                Text("Keep “\(problem.word)”").tag(problem.word)
                            }
                            .labelsHidden()
                            .frame(width: 170, alignment: .trailing)
                        }
                        .frame(height: 26)
                    }
                }
            }
            .frame(height: min(CGFloat(studio.review.count) * 28, 168))
            HStack {
                Button {
                    let fixed = VietnameseProofreader.fix(text, with: studio.changes)
                    studio.endReview()
                    text = fixed
                    studio.read(fixed, format: format, pace: pace)
                } label: {
                    Label(studio.changes.contains { $0.key != $0.value } ? "Fix and Create Audio" : "Create Audio", systemImage: "waveform")
                }
                .buttonStyle(CutButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .help("Change these words in the text and read it (⌘↩)")
                Spacer()
                Button("Cancel", action: studio.endReview)
                    .buttonStyle(CutButtonStyle())
                    .keyboardShortcut(.cancelAction)
                    .help("Go back to the text (Esc)")
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private func row(_ file: URL) -> some View {
        let open = studio.playing == file, playing = studio.isPlaying(file)
        let name = file.lastPathComponent
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                icon(playing ? "pause.fill" : "play.fill", playing ? "Pause" : "Play") { studio.togglePlaying(file) }
                Text(name).lineLimit(2).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(name)
                    .contentShape(Rectangle())
                    .onDrag { NSItemProvider(contentsOf: file) ?? NSItemProvider() }
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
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
            if open { scrubber.frame(height: 22) }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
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

    private func icon(_ name: String, _ label: String, help: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).font(.system(size: 10)) }
            .buttonStyle(CutButtonStyle(iconOnly: true))
            .accessibilityLabel(label)
            .help(help ?? label)
    }
}

private struct VoiceTextEditor: NSViewRepresentable {
    @Binding var text: String
    let size: CGFloat
    let inset: CGSize

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let view = scroll.documentView as! NSTextView
        scroll.drawsBackground = false
        view.drawsBackground = false
        view.isRichText = false
        view.textContainerInset = inset
        view.textContainer?.lineFragmentPadding = 0
        view.setAccessibilityLabel("Text to read")
        view.string = text
        view.allowsUndo = true
        view.delegate = context.coordinator
        view.textStorage?.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.textContainerInset != inset { view.textContainerInset = inset }
        let coordinator = context.coordinator
        coordinator.text = $text
        coordinator.setSize(size, in: view)
        if view.string != text {
            view.insertText(text, replacementRange: NSRange(location: 0, length: view.string.utf16.count))
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
        var text: Binding<String>?
        private var size: CGFloat?
        private var attributes: [NSAttributedString.Key: Any] = [:]

        func setSize(_ size: CGFloat, in view: NSTextView) {
            guard self.size != size else { return }
            self.size = size
            let font = NSFont.systemFont(ofSize: size)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = (font.ascender - font.descender + font.leading) * 0.35
            attributes = [.font: font, .paragraphStyle: paragraph]
            view.defaultParagraphStyle = paragraph
            // Restyle the existing storage to keep the selection and the text undo history.
            if let storage = view.textStorage, storage.length > 0 {
                storage.addAttributes(attributes, range: NSRange(location: 0, length: storage.length))
            }
            view.typingAttributes.merge(attributes) { _, new in new }
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, let text, text.wrappedValue != view.string else { return }
            text.wrappedValue = view.string
        }

        func textStorage(_ storage: NSTextStorage, willProcessEditing mask: NSTextStorageEditActions,
                         range: NSRange, changeInLength delta: Int) {
            // Undo can restore characters with the attributes they had at the time of deletion.
            if mask.contains(.editedCharacters), range.length > 0 { storage.addAttributes(attributes, range: range) }
        }
    }
}

private struct VoiceWindowInput: NSViewRepresentable {
    let changeTextSize: ((VoiceTextSize.Change) -> Void)?

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view] event in
            let handled = MainActor.assumeIsolated {
                guard let view, let window = view.window, event.window === window, window.isKeyWindow,
                      window.attachedSheet == nil, let changeTextSize = view.changeTextSize else { return false }
                let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control, .function])
                switch (event.charactersIgnoringModifiers, modifiers) {
                case ("-", .command): changeTextSize(.smaller)
                case ("=", .command), ("+", .command), ("+", [.command, .shift]): changeTextSize(.larger)
                case ("0", .command): changeTextSize(.reset)
                default: return false
                }
                return true
            }
            return handled ? nil : event
        }
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) { view.changeTextSize = changeTextSize }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        if let monitor = view.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Anchor: NSView {
        var monitor: Any?
        var changeTextSize: ((VoiceTextSize.Change) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let window, self?.window === window else { return }
                self?.fit(window)
            }
        }

        private func fit(_ window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen), let screen = window.screen ?? NSScreen.main else { return }
            let visible = screen.visibleFrame
            var frame = window.frame
            let defaults = UserDefaults.standard
            let expandedKey = "voiceWindowExpanded"
            if !defaults.bool(forKey: expandedKey) {
                let content = window.contentRect(forFrameRect: frame)
                // The old narrow frame may already have been raised to the new minimum by SwiftUI.
                if content.width <= VoiceView.minimumSize.width {
                    let size = CGSize(width: VoiceView.initialSize.width, height: max(content.height, VoiceView.initialSize.height))
                    frame.size = window.frameRect(forContentRect: CGRect(origin: .zero, size: size)).size
                    frame.origin = CGPoint(x: window.frame.midX - frame.width / 2, y: window.frame.midY - frame.height / 2)
                }
                defaults.set(true, forKey: expandedKey)
            }
            frame.size.width = min(frame.width, visible.width)
            frame.size.height = min(frame.height, visible.height)
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
            if frame != window.frame { window.setFrame(frame, display: true) }
        }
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
