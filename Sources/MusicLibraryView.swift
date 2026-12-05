import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

private enum MusicFilter: Hashable, Identifiable {
    case archive, youtube, all, favorites, local, style(String)

    var id: Self { self }
    var title: String {
        switch self {
        case .archive: "Internet Archive"
        case .youtube: "YouTube Audio Library"
        case .all: "All Tracks"
        case .favorites: "Favorites"
        case .local: "Local Files"
        case .style(let title): title
        }
    }
    var icon: String {
        switch self {
        case .archive: "tray.full"
        case .youtube: "play.rectangle"
        case .all: "music.note.list"
        case .favorites: "star"
        case .local: "arrow.down.circle"
        case .style: "music.note"
        }
    }
}

struct MusicLibraryView: View {
    @ObservedObject var editor: EditorModel
    @ObservedObject var library: MusicLibraryModel

    var body: some View {
        let songs = library.results
        let youtube = library.filter == .youtube
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                searchField
                Button(action: library.toggleFavorites) {
                    Image(systemName: library.filter == .favorites ? "star.fill" : "star")
                        .font(.system(size: 11))
                }
                .buttonStyle(CutButtonStyle(iconOnly: true))
                .help(library.filter == .favorites ? "Back to previous category" : "Open favorites")
                .accessibilityLabel("Favorites")
                .accessibilityAddTraits(library.filter == .favorites ? .isSelected : [])
                Button(action: library.chooseLocalFile) {
                    Image(systemName: "folder.badge.plus").font(.system(size: 11))
                }
                .buttonStyle(CutButtonStyle(iconOnly: true))
                .help(youtube ? "Import files downloaded from YouTube Studio" : "Import music from this Mac")
                .accessibilityLabel(youtube ? "Import YouTube Audio" : "Import Audio")
                .disabled(library.working)
            }
            if youtube {
                Link(destination: MusicLibrary.youtubeAudioLibrary) {
                    Label("Open Studio", systemImage: "arrow.up.right")
                        .lineLimit(1)
                }
                .buttonStyle(CutButtonStyle())
                .accessibilityLabel("Open YouTube Studio")
                .help("Open YouTube Audio Library in your browser")
            }

            if let error = library.error {
                Text(error).foregroundStyle(.red).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
            }
            if songs.isEmpty {
                Text(youtube && library.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                     ? "Import MP3s downloaded from YouTube Studio."
                     : "No matching tracks.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(songs) { song in songRow(song) }
                    }
                }
                .frame(maxHeight: .infinity)
            }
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
            Menu {
                ForEach(library.filters) { filter in
                    Button {
                        library.selectFilter(filter)
                    } label: {
                        Label(filter.title, systemImage: library.filter == filter ? "checkmark" : filter.icon)
                    }
                }
            } label: {
                Image(systemName: library.filter.icon)
                    .font(.system(size: 11))
                    .frame(width: 17, height: 20)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Music Library")
            .accessibilityValue(library.filter.title)
            .help("Music Library · \(library.filter.title)")

            TextField("Search tracks or artists", text: $library.query)
                .textFieldStyle(.plain)
                .accessibilityLabel("Search tracks or artists")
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
        let details = [song.artist, song.style, song.duration.map { cutClock($0) } ?? ""].filter { !$0.isEmpty }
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
                Text(song.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                if selected {
                    auditionPositionControls(withVideo: withVideo)
                } else {
                    Text(details.joined(separator: " · "))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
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
            Button { library.downloadAndInsert(song, into: editor) } label: {
                if library.workingSong == song.id {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: song.isLocal ? "plus" : "arrow.down.to.line").font(.system(size: 11))
                }
            }
            .accessibilityLabel(song.isLocal ? "Add \(song.title)" : "Download and add \(song.title)")
            .help(song.isLocal ? "Add from the start and loop to the end" : "Download, add from the start and loop to the end")
            .disabled(library.working || (song.isLocal && editor.duration <= 0))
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
    @Published fileprivate var filter = MusicFilter.archive
    @Published var query = ""
    @Published private(set) var favorites = Set(UserDefaults.standard.stringArray(forKey: "favoriteMusic") ?? [])
        .compactMap { URL(string: $0) }.reduce(into: Set<URL>()) { $0.insert($1) }
    @Published private(set) var songs: [LibrarySong] = []
    @Published private(set) var auditionedSong: LibrarySong?
    @Published private(set) var isAuditionPlaying = false
    @Published private(set) var workingSong: URL?
    @Published private(set) var working = false
    @Published var error: String?
    private var player: AVAudioPlayer?
    private var operation: Task<Void, Never>?
    private var auditionID: UUID?
    private var previousFilter = MusicFilter.archive
    private var removedArchiveSongs = Set(UserDefaults.standard.stringArray(forKey: "removedArchiveMusic") ?? [])

    var auditionPosition: Double { player?.currentTime ?? 0 }
    var auditionDuration: Double { player?.duration ?? 0 }

    fileprivate var filters: [MusicFilter] {
        [.archive, .youtube, .all, .favorites, .local] + Set(songs.compactMap { $0.download == nil ? nil : $0.style })
            .sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }).map(MusicFilter.style)
    }

    var results: [LibrarySong] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return songs.filter { song in
            let matchesGroup: Bool
            switch filter {
            case .all: matchesGroup = true
            case .archive: matchesGroup = song.download != nil
            case .youtube: matchesGroup = song.source == MusicLibrary.youtubeAudioLibrary
            case .favorites: matchesGroup = favorites.contains(song.id)
            case .local: matchesGroup = song.isLocal
            case .style(let style): matchesGroup = song.style == style
            }
            return matchesGroup && (text.isEmpty || song.title.localizedStandardContains(text) || song.artist.localizedStandardContains(text))
        }
    }

    func load() {
        guard let resources = Bundle.main.resourceURL else { return }
        do {
            let archive = try MusicLibrary.archive(in: resources)
                .filter { !removedArchiveSongs.contains($0.id.absoluteString) }
            songs = try archive + MusicLibrary.imported(from: .youtube) + MusicLibrary.imported()
        } catch {
            self.error = "Could not open the music library. \(error.localizedDescription)"
        }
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
            if song.download != nil {
                removedArchiveSongs.insert(song.id.absoluteString)
                UserDefaults.standard.set(removedArchiveSongs.sorted(), forKey: "removedArchiveMusic")
            }
            if favorites.remove(song.id) != nil { saveFavorites() }
            songs.removeAll { $0.id == song.id }
            error = nil
        } catch {
            self.error = "Could not remove the track. \(error.localizedDescription)"
        }
    }

    fileprivate func selectFilter(_ filter: MusicFilter) {
        guard filter != self.filter else { return }
        if filter == .favorites { previousFilter = self.filter }
        self.filter = filter
    }

    func toggleFavorites() {
        selectFilter(filter == .favorites ? previousFilter : .favorites)
    }

    func chooseLocalFile() {
        let youtube = filter == .youtube
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = youtube
        if youtube { panel.directoryURL = .downloadsDirectory }
        panel.prompt = "Import Audio"
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        guard !urls.isEmpty else { return }
        let source: MusicLibrary.ImportSource = youtube ? .youtube : .personal
        perform {
            var failures: [String] = []
            for url in urls {
                do {
                    _ = try await MusicLibrary.importFile(url, from: source)
                } catch {
                    failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
            self.load()
            self.selectFilter(youtube ? .youtube : .local)
            if !failures.isEmpty { self.error = failures.joined(separator: "\n") }
        }
    }

    func downloadAndInsert(_ song: LibrarySong, into editor: EditorModel) {
        editor.stopMusicPreview()
        stop()
        let project = editor.projectID
        perform(song: song) {
            try await MusicLibrary.ensureLocal(song)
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
            try await MusicLibrary.ensureLocal(song)
            try Task.checkCancellation()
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
        operation = Task {
            defer {
                self.workingSong = nil
                self.working = false
                self.operation = nil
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
