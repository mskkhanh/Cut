import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PodcastStudio: NSObject, ObservableObject, AVAudioPlayerDelegate {
    enum Picture: String, CaseIterable {
        case avatar, background

        var title: String { self == .avatar ? "Avatar" : "Picture" }
    }

    static let sizes: [OutputSize] = [.landscape, .fullHD, .square, .portrait]

    @Published private(set) var audio: URL?
    @Published private(set) var readings: [URL] = []
    @Published private(set) var pictures: [Picture: CGImage] = [:]
    @Published private(set) var wave: PodcastWave?
    @Published private(set) var preview: PodcastArt?
    @Published private(set) var progress: Double?
    @Published private(set) var pendingDraft: (draft: PodcastDraft, size: OutputSize)?
    @Published private(set) var playing = false
    @Published var error: String?
    @Published var size = OutputSize(rawValue: UserDefaults.standard.string(forKey: "podcastSize") ?? "") ?? .landscape {
        didSet {
            UserDefaults.standard.set(size.rawValue, forKey: "podcastSize")
            refreshPreview()
        }
    }

    private let support: URL
    private var player: AVAudioPlayer?
    private var listening: Task<Void, Never>?
    private var making: Task<Void, Never>?

    init(support: URL = .applicationSupportDirectory.appendingPathComponent("Cut/Podcast", isDirectory: true)) {
        self.support = support
        super.init()
        for picture in Picture.allCases { pictures[picture] = Self.read(file(for: picture), as: picture) }
        refreshPreview()
    }

    /// Where people post a video of the chosen size.
    var destination: String {
        switch size {
        case .landscape: "YouTube"
        case .fullHD: "YouTube Shorts, TikTok, Reels"
        default: "Facebook, Instagram"
        }
    }
    var length: Double { player?.duration ?? 0 }
    var position: Double {
        get { player?.currentTime ?? 0 }
        set {
            objectWillChange.send()
            player?.currentTime = min(max(0, newValue), max(0, length - 0.05))
        }
    }
    var canCreate: Bool { wave != nil && progress == nil }

    func load() {
        readings = VoiceStore.local.readings()
        refreshPreview()
        if audio == nil, let newest = readings.first { use(newest) }
    }

    // MARK: Sound

    func use(_ file: URL) {
        guard progress == nil else { return }
        pause()
        listening?.cancel()
        audio = file
        wave = nil
        error = nil
        player = nil
        listening = Task {
            do {
                let player = try AVAudioPlayer(contentsOf: file)
                player.delegate = self
                let wave = try await Task.detached(priority: .userInitiated) { try await PodcastWave(audio: file) }.value
                guard !Task.isCancelled else { return }
                self.player = player
                self.wave = wave
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func chooseAudio() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        if panel.runModal() == .OK, let file = panel.url { use(file) }
    }

    func togglePlaying() {
        guard let player else { return }
        if playing { pause() } else {
            player.play()
            playing = true
        }
    }

    func pause() {
        player?.pause()
        playing = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in playing = false }
    }

    // MARK: Pictures

    func choose(_ picture: Picture) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK, let file = panel.url { set(picture, to: file) }
    }

    /// Cut keeps its own copy, so the next podcast starts with the same pictures.
    func set(_ picture: Picture, to source: URL) {
        guard let image = Self.read(source, as: picture) else {
            error = "Cut could not open this picture."
            return
        }
        do {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            try Data(contentsOf: source).write(to: file(for: picture), options: .atomic)
        } catch {
            self.error = error.localizedDescription
            return
        }
        pictures[picture] = image
        error = nil
        refreshPreview()
    }

    func remove(_ picture: Picture) {
        try? FileManager.default.removeItem(at: file(for: picture))
        pictures[picture] = nil
        refreshPreview()
    }

    private func file(for picture: Picture) -> URL { support.appendingPathComponent(picture.rawValue) }

    private static func read(_ file: URL, as picture: Picture) -> CGImage? {
        picture == .avatar ? PodcastArt.loadAvatar(file) : PodcastArt.load(file)
    }

    private func refreshPreview() {
        let full = size.dimensions
        preview = try? PodcastArt(size: CGSize(width: full.width / 2, height: full.height / 2),
                                  avatar: pictures[.avatar], background: pictures[.background], layout: .last)
    }

    // MARK: Video

    func create() {
        guard canCreate, let audio else { return }
        pause()
        error = nil
        progress = 0
        let size = size
        making = Task { [self] in
            defer { making = nil }
            do {
                let video = try await PodcastDraft.makeVideo(audio: audio, size: size) { value in
                    Task { @MainActor [weak self = self] in if self?.making != nil { self?.progress = value } }
                }
                let draft = PodcastDraft(voice: audio.deletingPathExtension().lastPathComponent, video: video,
                                         avatar: pictures[.avatar] == nil ? nil : file(for: .avatar),
                                         picture: pictures[.background] == nil ? nil : file(for: .background))
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: video.deletingLastPathComponent())
                    progress = nil
                    return
                }
                progress = 1
                pendingDraft = (draft, size)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
                progress = nil
            }
        }
    }

    func didOpenDraft() {
        pendingDraft = nil
        progress = nil
    }

    func cancel() {
        making?.cancel()
        if let pendingDraft {
            try? FileManager.default.removeItem(at: pendingDraft.draft.video.deletingLastPathComponent())
            didOpenDraft()
        }
    }
}

struct PodcastView: View {
    @ObservedObject var studio: PodcastStudio
    @ObservedObject var editor: EditorModel

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(spacing: 8) {
                preview
                transport
            }
            controls.frame(width: 220)
        }
        .padding(16)
        .frame(minWidth: 600, maxWidth: .infinity, minHeight: 440, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .font(.system(size: 12))
        .controlSize(.small)
        .tint(.gray)
        .onAppear(perform: studio.load)
        .onDisappear(perform: studio.pause)
    }

    private var preview: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !studio.playing)) { _ in
            ZStack {
                if let art = studio.preview, let image = art.image(bars: bars) {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityLabel("Podcast Preview")
    }

    private var bars: ArraySlice<Float> {
        studio.wave?.bars(at: Int(studio.position * Double(PodcastWave.frameRate)))
            ?? ArraySlice(repeating: 0, count: PodcastWave.bands)
    }

    private var transport: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: !studio.playing)) { _ in
            HStack(spacing: 8) {
                icon(studio.playing ? "pause.fill" : "play.fill", studio.playing ? "Pause (Space)" : "Play (Space)",
                     action: studio.togglePlaying)
                    .keyboardShortcut(.space, modifiers: [])
                Text(cutClock(studio.position))
                Slider(value: Binding { studio.position } set: { studio.position = $0 }, in: 0...max(studio.length, 0.1))
                    .controlSize(.mini)
                    .accessibilityLabel("Position")
                Text(cutClock(studio.length))
            }
            .font(.system(size: 10).monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .disabled(studio.wave == nil || studio.progress != nil)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Voice") {
                Menu {
                    ForEach(studio.readings.prefix(15), id: \.self) { file in
                        Button(file.lastPathComponent) { studio.use(file) }
                    }
                    if !studio.readings.isEmpty { Divider() }
                    Button("Choose File…", action: studio.chooseAudio)
                } label: {
                    Text(studio.audio?.lastPathComponent ?? "Choose a recording").lineLimit(1).truncationMode(.middle)
                }
                .help("Choose the sound of the podcast")
            }
            HStack(alignment: .top, spacing: 12) {
                ForEach(PodcastStudio.Picture.allCases, id: \.self) { picture in
                    section(picture.title) { well(picture) }
                }
            }
            section("Size") {
                Picker("Size", selection: $studio.size) {
                    ForEach(PodcastStudio.sizes) { Text($0.ratio).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text("\(studio.destination) · \(studio.size.label)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            if let error = studio.error {
                Text(error).font(.system(size: 11)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let progress = studio.progress {
                HStack(spacing: 8) {
                    if studio.pendingDraft != nil {
                        Text("Waiting for the editor…").foregroundStyle(.secondary)
                    } else {
                        ProgressView(value: progress).accessibilityLabel("Creating video")
                    }
                    icon("xmark", "Cancel", action: studio.cancel).keyboardShortcut(.cancelAction)
                }
                .frame(height: 24)
            } else {
                Button(action: studio.create) {
                    Label("Create Video", systemImage: "film")
                }
                .buttonStyle(CutButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .help("Create the video and open it in Cut (⌘↩)")
                .disabled(!studio.canCreate || editor.busy)
            }
        }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).foregroundStyle(.secondary)
            content()
        }
    }

    private func well(_ picture: PodcastStudio.Picture) -> some View {
        let shape = picture == .avatar ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 8))
        let image = studio.pictures[picture]
        return Button { studio.choose(picture) } label: {
            ZStack {
                Color.primary.opacity(0.06)
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else {
                    Image(systemName: "plus").foregroundStyle(.secondary)
                }
            }
            .frame(width: 88, height: 88)
            .clipShape(shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Choose \(picture.title)")
        .help("Click to choose, or drop a picture here")
        .overlay(alignment: .topTrailing) {
            if image != nil { icon("xmark", "Remove \(picture.title)") { studio.remove(picture) } }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL { Task { @MainActor in studio.set(picture, to: url) } }
            }
            return true
        }
        .disabled(studio.progress != nil)
    }

    private func icon(_ name: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).font(.system(size: 10)) }
            .buttonStyle(CutButtonStyle(iconOnly: true))
            .accessibilityLabel(label)
            .help(label)
    }
}

/// Opens the Podcast window, with a recording when one is given.
struct PodcastButton<Label: View>: View {
    let studio: PodcastStudio
    var audio: URL?
    @ViewBuilder let label: Label
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button {
            if let audio { studio.use(audio) }
            openWindow(id: "podcast")
        } label: { label }
    }
}

/// Drag the avatar in the preview to move it, or its corner to resize it.
struct PodcastAvatarHandle: View {
    /// How far the resize dot is from the middle along both axes, as a part of the side.
    private static let handle = 0.35
    @ObservedObject var editor: EditorModel
    private var hovering = State<Bool>(initialValue: false)

    init(editor: EditorModel) { self.editor = editor }

    var body: some View {
        GeometryReader { proxy in
            let full = editor.outputDimensions
            let shown = proxy.size.width / full.width
            let layout = editor.movingLayout ?? editor.podcastLayout
            let sentence = editor.podcastSentenceLayout
            let area = layout.avatarArea(in: full, sentence: sentence)
            let side = area.width * shown
            let active = hovering.wrappedValue || editor.movingLayout != nil
            let dragImage = editor.podcastDragImage(width: proxy.size.width)
            ZStack(alignment: .topLeading) {
                if let sentence, let dragImage {
                    Image(decorative: dragImage, scale: 1).resizable()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .frame(height: (full.height - sentence.band.maxY) * shown, alignment: .top)
                        .clipped()
                        .allowsHitTesting(false)
                }
                ZStack {
                    ZStack {
                        if editor.movingLayout != nil && dragImage == nil {
                            Circle().fill(.black.opacity(0.55))
                            if let avatar = editor.podcast?.avatar {
                                Image(decorative: avatar, scale: 1).resizable().scaledToFill()
                                    .frame(width: side / 1.62, height: side / 1.62).clipShape(Circle())
                            }
                        }
                        Circle().strokeBorder(.white.opacity(active ? 0.7 : 0), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    }
                    .contentShape(Circle())
                    .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("podcast"))
                        .onChanged { move(by: $0.translation, shown: shown, full: full) }
                        .onEnded { _ in finish() })
                    Circle().fill(.white).frame(width: 11, height: 11)
                        .overlay { Circle().strokeBorder(.black.opacity(0.4), lineWidth: 1) }
                        .opacity(active ? 1 : 0)
                        .padding(7)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("podcast"))
                            .onChanged { resize(to: $0.location, shown: shown, full: full) }
                            .onEnded { _ in finish() })
                        .help("Drag to resize")
                        .position(x: side * (0.5 + Self.handle), y: side * (0.5 + Self.handle))
                }
                .frame(width: side, height: side)
                .onHover { hovering.wrappedValue = $0 }
                .help("Drag to move the avatar")
                .position(x: area.midX * shown, y: area.midY * shown)
            }
        }
        .coordinateSpace(name: "podcast")
        .accessibilityElement()
        .accessibilityLabel("Avatar position")
    }

    private func move(by distance: CGSize, shown: Double, full: CGSize) {
        var layout = editor.podcastLayout
        let sentence = editor.podcastSentenceLayout
        let start = layout.avatarArea(in: full, sentence: sentence)
        layout.position = CGPoint(x: (start.midX + distance.width / shown) / full.width,
                                  y: (start.midY + distance.height / shown) / full.height)
        if sentence == nil {
            let end = layout.avatarArea(in: full)
            layout.position = CGPoint(x: end.midX / full.width, y: end.midY / full.height)
        } else if let point = layout.position {
            layout.position = CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
        }
        editor.movingLayout = layout
    }

    private func resize(to point: CGPoint, shown: Double, full: CGSize) {
        var layout = editor.podcastLayout
        let sentence = editor.podcastSentenceLayout
        let area = layout.avatarArea(in: full, sentence: sentence)
        if sentence == nil { layout.position = CGPoint(x: area.midX / full.width, y: area.midY / full.height) }
        let distance = max(point.x / shown - area.midX, point.y / shown - area.midY)
        var unit = layout
        unit.scale = 1
        let widthPerScale = sentence == nil ? area.width / layout.effectiveScale(in: full) : unit.radius(in: full) * 0.72 * 3.24
        let scale = distance / (max(1, widthPerScale) * Self.handle)
        layout.scale = min(PodcastLayout.scales.upperBound, max(PodcastLayout.scales.lowerBound, scale))
        editor.movingLayout = layout
    }

    private func finish() { if let layout = editor.movingLayout { editor.setPodcastLayout(layout) } }
}

/// The look of a podcast: template, words and avatar size.
struct PodcastControls: View {
    @ObservedObject var editor: EditorModel
    @FocusState private var focusedField: EditorModel.ContinuousEdit?

    var body: some View {
        let layout = editor.movingLayout ?? editor.podcastLayout
        let size = editor.outputDimensions
        let scale = layout.effectiveScale(in: size)
        VStack(alignment: .leading, spacing: 9) {
            Divider().padding(.vertical, 1)
            Text("Template")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 7) {
                ForEach(PodcastTemplate.allCases) { template in card(template, selected: layout.template == template) }
            }
            if editor.podcastPicture != nil && layout.template != .plain {
                Text("Your picture covers the template's background.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            field("Episode", "Episode 1", .podcastEpisode,
                  Binding { editor.podcastLayout.episode } set: { editor.setPodcastText(episode: $0) })
            field("Title", "Title of this episode", .podcastTitle,
                  Binding { editor.podcastLayout.title } set: { editor.setPodcastText(title: $0) })
            HStack(spacing: 8) {
                Text("Avatar").frame(width: 52, alignment: .leading)
                Slider(value: Binding { scale } set: { value in
                    var next = editor.movingLayout ?? editor.podcastLayout
                    next.scale = value
                    editor.movingLayout = next
                }, in: PodcastLayout.scales) { editing in
                    if !editing, let next = editor.movingLayout { editor.setPodcastLayout(next) }
                }
                .accessibilityLabel("Avatar size")
                Text(scale.formatted(.percent.precision(.fractionLength(0))))
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
                Button {
                    var next = editor.podcastLayout
                    next.position = nil
                    next.scale = nil
                    editor.setPodcastLayout(next)
                } label: { Image(systemName: "arrow.counterclockwise").font(.system(size: 10)) }
                    .buttonStyle(CutButtonStyle(iconOnly: true))
                    .accessibilityLabel("Reset the avatar")
                    .help("Reset the avatar's place and size")
                    .disabled(layout.position == nil && scale == PodcastLayout.defaultScale(in: size))
            }
        }
        .tint(.gray)
        .onChange(of: focusedField) { old, new in
            if let old { editor.setContinuousEdit(old, editing: false) }
            if let new { editor.setContinuousEdit(new, editing: true) }
        }
        .onDisappear {
            if let focusedField { editor.setContinuousEdit(focusedField, editing: false) }
        }
    }

    private func card(_ template: PodcastTemplate, selected: Bool) -> some View {
        Button {
            var next = editor.podcastLayout
            next.template = template
            next.position = nil
            next.scale = nil
            editor.setPodcastLayout(next)
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    Color.primary.opacity(0.06)
                    if let picture = editor.templatePictures[template] {
                        Image(decorative: picture, scale: 1).resizable().scaledToFill()
                    }
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay {
                    RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(selected ? 0.8 : 0.15), lineWidth: selected ? 1.5 : 1)
                }
                Text(template.label).font(.system(size: 9)).foregroundStyle(selected ? .primary : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(template.label) Template")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func field(_ name: String, _ example: String, _ field: EditorModel.ContinuousEdit, _ text: Binding<String>) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name).frame(width: 52, alignment: .leading)
            TextField(example, text: text, axis: .vertical).lineLimit(1...3).textFieldStyle(.roundedBorder).accessibilityLabel(name)
                .focused($focusedField, equals: field)
        }
    }
}
