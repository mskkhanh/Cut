import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct MusicLibraryView: View {
    @ObservedObject var editor: EditorModel
    @ObservedObject var library: MusicLibraryModel

    var body: some View {
        let songs = library.results
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                searchField
                Button(action: library.toggleFavorites) {
                    Image(systemName: library.favoritesOnly ? "star.fill" : "star")
                        .font(.system(size: 11))
                }
                .buttonStyle(CutButtonStyle(iconOnly: true))
                .help(library.favoritesOnly ? "Show all tracks" : "Show favorites")
                .accessibilityLabel("Favorites")
                .accessibilityAddTraits(library.favoritesOnly ? .isSelected : [])
                Button(action: library.chooseLocalFiles) {
                    Image(systemName: "folder.badge.plus").font(.system(size: 11))
                }
                .buttonStyle(CutButtonStyle(iconOnly: true))
                .help("Add music from this Mac")
                .accessibilityLabel("Add Music")
                .disabled(library.working)
            }

            if let error = library.error {
                Text(error).foregroundStyle(.red).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
            }
            Group {
                if library.songs.isEmpty {
                    VStack(spacing: 8) {
                        Text("Add music from this Mac.").foregroundStyle(.secondary)
                        Button("Add Music…", action: library.chooseLocalFiles)
                            .buttonStyle(CutButtonStyle())
                            .disabled(library.working)
                    }
                } else if songs.isEmpty {
                    Text(library.favoritesOnly && !library.songs.contains { library.favorites.contains($0.id) }
                         ? "No favorites yet." : "No matching tracks.")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(songs) { song in songRow(song) }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onDrop(of: [.fileURL], isTargeted: nil, perform: library.dropFiles)
        }
        .controlSize(.small)
        .onChange(of: songs.map(\.id)) { _, visibleIDs in
            if let id = library.auditionedSong?.id, !visibleIDs.contains(id) {
                library.stop()
            }
        }
        .onChange(of: library.auditionedSong?.id) { _, id in
            if editor.musicPreviewID != id { editor.stopMusicPreview() }
        }
        .onAppear(perform: library.load)
        .onDisappear {
            editor.stopMusicPreview()
            library.stop()
        }
    }

    private var searchField: some View {
        HStack(spacing: 3) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.gray)
                .frame(width: 17, height: 20)
                .accessibilityHidden(true)

            TextField("Search tracks", text: $library.query)
                .textFieldStyle(.plain)
                .accessibilityLabel("Search tracks")
            if library.working { ProgressView().controlSize(.mini) }
        }
        .padding(.leading, 4)
        .padding(.trailing, 6)
        .frame(height: 24)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary).allowsHitTesting(false) }
    }

    private func songRow(_ song: LibrarySong) -> some View {
        let selected = library.auditionedSong?.id == song.id
        let withVideo = editor.musicPreviewID == song.id
        let playing = withVideo ? editor.isPlaying : selected && library.isAuditionPlaying
        let favorite = library.favorites.contains(song.id)
        return HStack(spacing: 8) {
            Button {
                if withVideo {
                    editor.togglePlayback()
                } else {
                    editor.stopMusicPreview()
                    editor.pauseForMusicAudition()
                    library.audition(song)
                }
            } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 9))
            }
            .accessibilityLabel(playing ? "Pause \(song.title)"
                                : selected ? "Resume preview of \(song.title)" : "Preview \(song.title)")
            .disabled(library.working && !selected)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(song.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    if let duration = library.durations[song.id] {
                        Text(cutClock(duration)).font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                if selected {
                    auditionPositionControls(withVideo: withVideo)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if selected {
                if editor.duration > 0 {
                    Button { library.listenWithVideo(song, in: editor) } label: {
                        Image(systemName: withVideo ? "play.rectangle.fill" : "play.rectangle")
                            .font(.system(size: 11))
                    }
                    .accessibilityLabel(withVideo ? "Stop video preview" : "Play with video")
                    .accessibilityAddTraits(withVideo ? .isSelected : [])
                    .help(withVideo ? "Stop previewing with video" : "Preview this track with the video")
                    .disabled(library.working || editor.busy)
                }
                Button(action: library.stop) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                }
                .accessibilityLabel("Close Preview")
                .help("Close Preview")
            }
            Button { library.favorite(song) } label: {
                Image(systemName: favorite ? "star.fill" : "star").font(.system(size: 11))
            }
            .accessibilityLabel(favorite ? "Unfavorite \(song.title)" : "Favorite \(song.title)")
            Button { library.insert(song, into: editor) } label: {
                if library.workingSong == song.id {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "plus").font(.system(size: 11))
                }
            }
            .accessibilityLabel("Add \(song.title)")
            .help("Add from the start and loop to the end")
            .disabled(library.working || editor.busy || editor.duration <= 0)
        }
        .buttonStyle(CutButtonStyle(iconOnly: true))
        .padding(.horizontal, 7)
        .frame(minHeight: 39)
        .background(selected ? Color.primary.opacity(0.085) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .contextMenu {
            Button("Remove from Library", systemImage: "trash", role: .destructive) {
                library.removeSong(song)
            }
            .disabled(library.working)
        }
    }

    private func auditionPositionControls(withVideo: Bool) -> some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            let position = withVideo ? editor.currentTime : library.auditionPosition
            let duration = withVideo ? editor.duration : library.auditionDuration
            HStack(spacing: 7) {
                Text("\(cutClock(position)) / \(cutClock(duration))")
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Slider(value: Binding(get: { withVideo ? editor.currentTime : library.auditionPosition }, set: { time in
                    if withVideo { editor.seek(to: time) } else { library.seekAudition(time) }
                }), in: 0...max(duration, 0.001))
                    .controlSize(.mini)
                    .accessibilityLabel("Preview Position")
                    .accessibilityValue(cutClock(position))
            }
        }
    }
}

@MainActor
final class MusicLibraryModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var favoritesOnly = false
    @Published var query = ""
    @Published private(set) var favorites = Set(UserDefaults.standard.stringArray(forKey: "favoriteMusic") ?? [])
        .compactMap { URL(string: $0) }.reduce(into: Set<URL>()) { $0.insert($1) }
    @Published private(set) var songs: [LibrarySong] = []
    @Published private(set) var durations: [URL: Double] = [:]
    @Published private(set) var auditionedSong: LibrarySong?
    @Published private(set) var isAuditionPlaying = false
    @Published private(set) var workingSong: URL?
    @Published private(set) var working = false
    @Published var error: String?
    private var player: AVAudioPlayer?
    private var durationTask: Task<Void, Never>?
    private var auditionID: UUID?

    var auditionPosition: Double { player?.currentTime ?? 0 }
    var auditionDuration: Double { player?.duration ?? 0 }

    var results: [LibrarySong] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return songs.filter { song in
            (!favoritesOnly || favorites.contains(song.id)) && (text.isEmpty || song.title.localizedStandardContains(text))
        }
    }

    func load() {
        do {
            songs = try MusicLibrary.imported()
            loadDurations()
        } catch {
            self.error = "Could not open the music library. \(error.localizedDescription)"
        }
    }

    private func loadDurations() {
        durationTask?.cancel()
        let ids = Set(songs.map(\.id))
        durations = durations.filter { ids.contains($0.key) }
        let pending = songs.map(\.id).filter { durations[$0] == nil }
        guard !pending.isEmpty else { return }
        durationTask = Task.detached(priority: .utility) { [weak self] in
            for url in pending {
                guard !Task.isCancelled else { return }
                if let duration = (try? await AVURLAsset(url: url).load(.duration))?.seconds,
                   duration.isFinite, duration >= 0 {
                    await self?.setDuration(duration, for: url)
                }
            }
        }
    }

    private func setDuration(_ duration: Double, for url: URL) {
        guard !Task.isCancelled, songs.contains(where: { $0.id == url }) else { return }
        durations[url] = duration
    }

    func favorite(_ song: LibrarySong) {
        if favorites.remove(song.id) == nil { favorites.insert(song.id) }
        saveFavorites()
    }

    private func saveFavorites() {
        UserDefaults.standard.set(favorites.map(\.absoluteString).sorted(), forKey: "favoriteMusic")
    }

    func removeSong(_ song: LibrarySong) {
        guard !working, songs.contains(where: { $0.id == song.id }) else { return }
        if auditionedSong?.id == song.id { stop() }
        do {
            try MusicLibrary.trashStoredCopy(of: song)
            if favorites.remove(song.id) != nil { saveFavorites() }
            songs.removeAll { $0.id == song.id }
            durations.removeValue(forKey: song.id)
            error = nil
        } catch {
            self.error = "Could not remove the track. \(error.localizedDescription)"
        }
    }

    func toggleFavorites() {
        favoritesOnly.toggle()
    }

    func chooseLocalFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add Music"
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        perform { try await self.importFiles(urls) }
    }

    func dropFiles(_ providers: [NSItemProvider]) -> Bool {
        guard !working, !providers.isEmpty else { return false }
        let (stream, continuation) = AsyncStream<URL>.makeStream()
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { continuation.yield(url) }
                group.leave()
            }
        }
        group.notify(queue: .main) { continuation.finish() }
        perform {
            var urls: [URL] = []
            for await url in stream { urls.append(url) }
            try await self.importFiles(urls)
        }
        return true
    }

    private func importFiles(_ urls: [URL]) async throws {
        guard !urls.isEmpty else { throw CutError.message("Choose an audio file.") }
        var failures: [String] = []
        for url in urls {
            do {
                _ = try await MusicLibrary.importFile(url)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if failures.count < urls.count {
            favoritesOnly = false
            query = ""
            load()
        }
        if !failures.isEmpty { throw CutError.message(failures.joined(separator: "\n")) }
    }

    func insert(_ song: LibrarySong, into editor: EditorModel) {
        editor.stopMusicPreview()
        stop()
        let project = editor.projectID
        perform(song: song) {
            try await editor.addMusic(song, to: project)
        }
    }

    func listenWithVideo(_ song: LibrarySong, in editor: EditorModel) {
        if editor.musicPreviewID == song.id {
            editor.stopMusicPreview()
            return
        }
        guard !working, !editor.busy, let request = auditionID, auditionedSong?.id == song.id else { return }
        player?.pause()
        isAuditionPlaying = false
        let project = editor.projectID
        perform(song: song) {
            let music = try await MusicSource(song: song, preserveForEditing: true)
            guard self.auditionID == request, editor.projectID == project else { return }
            editor.listenToMusicInVideo(music)
        }
    }

    func audition(_ song: LibrarySong) {
        if auditionedSong?.id == song.id {
            toggleAuditionPlayback()
            return
        }
        guard !working else { return }
        stop()
        let request = UUID()
        auditionID = request
        perform(song: song) {
            guard self.auditionID == request, self.results.contains(where: { $0.id == song.id }) else { return }
            let audition = try AVAudioPlayer(contentsOf: song.url)
            audition.delegate = self
            audition.volume = 0.35
            guard audition.play() else {
                throw CutError.message("Could not play this track.")
            }
            self.player = audition
            self.auditionedSong = song
            self.isAuditionPlaying = true
        }
    }

    private func toggleAuditionPlayback() {
        guard let player else { return }
        if isAuditionPlaying {
            player.pause()
            isAuditionPlaying = false
        } else if player.play() {
            isAuditionPlaying = true
        } else {
            stop()
            error = "Could not resume this track."
        }
    }

    func seekAudition(_ position: Double) {
        guard let player, position.isFinite else { return }
        player.currentTime = min(max(0, position), max(0, player.duration - 0.01))
    }

    private func perform(song: LibrarySong? = nil, action: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        working = true
        workingSong = song?.id
        error = nil
        Task {
            defer {
                self.workingSong = nil
                self.working = false
            }
            do {
                try await action()
            } catch where !Task.isCancelled {
                self.error = error.localizedDescription
            } catch {}
        }
    }

    func stop() {
        auditionID = nil
        player?.stop()
        player = nil
        auditionedSong = nil
        isAuditionPlaying = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self, weak player] in
            if self?.player === player { self?.stop() }
        }
    }
}
