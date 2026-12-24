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
                                  avatar: pictures[.avatar], background: pictures[.background])
    }

    // MARK: Video

    func create(completed: @escaping @MainActor (PodcastDraft, OutputSize) -> Void) {
        guard canCreate, let audio else { return }
        pause()
        error = nil
        progress = 0
        let size = size
        making = Task {
            do {
                let video = try await PodcastDraft.makeVideo(audio: audio, size: size) { value in
                    Task { @MainActor [weak self] in if self?.progress != nil { self?.progress = value } }
                }
                progress = nil
                completed(PodcastDraft(voice: audio.deletingPathExtension().lastPathComponent, video: video,
                                       avatar: pictures[.avatar] == nil ? nil : file(for: .avatar),
                                       picture: pictures[.background] == nil ? nil : file(for: .background)), size)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
                progress = nil
            }
        }
    }

    func cancel() { making?.cancel() }
}

struct PodcastView: View {
    @ObservedObject var studio: PodcastStudio
    @ObservedObject var editor: EditorModel
    @Environment(\.openWindow) private var openWindow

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
                    ProgressView(value: progress).accessibilityLabel("Creating video")
                    icon("xmark", "Cancel", action: studio.cancel).keyboardShortcut(.cancelAction)
                }
                .frame(height: 24)
            } else {
                Button { studio.create(completed: open) } label: {
                    Label("Create Video", systemImage: "film")
                }
                .buttonStyle(CutButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .help("Create the video and open it in Cut (⌘↩)")
                .disabled(!studio.canCreate || editor.busy)
            }
        }
    }

    private func open(_ draft: PodcastDraft, size: OutputSize) {
        editor.open(draft.video, size: size, framing: .fill, podcast: draft)
        openWindow(id: "editor")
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
