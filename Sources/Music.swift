import AVFoundation
import Foundation
import UniformTypeIdentifiers

struct LibrarySong: Codable, Identifiable, Sendable {
    var id: URL { download?.url ?? url }
    let title: String
    let artist: String
    let style: String
    let source: URL?
    let license: String?
    let url: URL
    var duration: Double?
    var download: ArchiveDownload?

    var isLocal: Bool {
        guard let download else { return true }
        return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == download.bytes
    }
}

struct ArchiveDownload: Codable, Sendable {
    let url: URL
    let bytes: Int
}

struct MusicSource: @unchecked Sendable {
    let song: LibrarySong
    let asset: AVURLAsset
    let track: AVAssetTrack
    let range: CMTimeRange
    private let workingCopy: MusicWorkingCopy?

    var duration: Double { range.duration.seconds }

    init(song: LibrarySong, preserveForEditing: Bool = false, file: URL? = nil) async throws {
        let input = file ?? song.url
        let workingCopy = preserveForEditing ? try MusicWorkingCopy(original: input) : nil
        let asset = AVURLAsset(url: workingCopy?.url ?? input)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw CutError.message("This file has no audio track.")
        }
        let range = try await track.load(.timeRange)
        guard range.start.isNumeric, range.duration.isNumeric, range.duration.seconds >= 0.05 else {
            throw CutError.message("Cut could not read the audio duration.")
        }
        self.song = song
        self.asset = asset
        self.track = track
        self.range = range
        self.workingCopy = workingCopy
    }
}

private final class MusicWorkingCopy: Sendable {
    let url: URL

    init(original: URL) throws {
        url = URL.temporaryDirectory.appendingPathComponent("Cut-audio-\(UUID().uuidString)")
            .appendingPathExtension(original.pathExtension)
        try FileManager.default.copyItem(at: original, to: url)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

struct MusicClip: Identifiable, Sendable {
    var id = UUID()
    let music: MusicSource
    let start: Double
    let length: Double
    var volume = 0.20

    var end: Double { start + length }

    func visible(in duration: Double) -> Span? {
        Span(start: start, end: end).intersection(Span(start: 0, end: duration))
    }

    func moved(near position: Double, in duration: Double, on clips: [Self]) -> Self? {
        guard position.isFinite, duration > 0 else { return nil }
        let desired = (position * 30).rounded() / 30
        let lastStart = duration - min(0.1, length)
        guard lastStart >= 0 else { return nil }
        let occupied = clips.filter { $0.id != id }.sorted { $0.start < $1.start }
        var candidates: [Double] = []
        var gapStart = 0.0
        for next in occupied {
            let gapEnd = min(lastStart, next.start - length)
            if gapStart <= gapEnd {
                candidates.append(min(gapEnd, max(gapStart, desired)))
            }
            gapStart = max(gapStart, next.end)
        }
        // At the end of the film, keep the full source range and clip just the rendered part.
        if gapStart <= lastStart { candidates.append(min(lastStart, max(gapStart, desired))) }
        guard let closest = candidates.min(by: { abs($0 - desired) < abs($1 - desired) }) else { return nil }
        return MusicClip(id: id, music: music, start: closest, length: length, volume: volume)
    }

    static func fill(_ music: MusicSource, duration: Double) -> [Self] {
        guard duration.isFinite, duration > 0 else { return [] }
        var result: [Self] = []
        var next = 0.0
        while next < duration - 0.000001 {
            let length = min(music.duration, duration - next)
            result.append(MusicClip(music: music, start: next, length: length))
            next += length
        }
        return result
    }

}

enum MusicLibrary {
    enum ImportSource {
        case personal, youtube
    }

    private struct ArchiveEntry: Decodable {
        let filename: String
        let title: String
        let artist: String
        let style: String
        let duration: Double
        let bytes: Int
        let credit: URL
    }

    private static let archiveURL = URL(string: "https://archive.org/download/abook-music-freepd-cc0/")!
    static let youtubeAudioLibrary = URL(string: "https://www.youtube.com/audiolibrary")!

    private static var directory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("Cut/Music", isDirectory: true)
    }

    private static var archiveDirectory: URL { directory.appendingPathComponent("Archive", isDirectory: true) }

    private static func importDirectory(for source: ImportSource) -> URL {
        source == .youtube ? directory.appendingPathComponent("YouTube", isDirectory: true) : directory
    }

    static func archive(in resources: URL) throws -> [LibrarySong] {
        let catalog = resources.appendingPathComponent("Music/archive.json")
        let entries = try JSONDecoder().decode([ArchiveEntry].self, from: Data(contentsOf: catalog))
        return entries.map { entry in
            LibrarySong(title: entry.title, artist: entry.artist, style: entry.style, source: entry.credit,
                        license: "CC0 1.0", url: archiveDirectory.appendingPathComponent(entry.filename),
                        duration: entry.duration, download: ArchiveDownload(
                            url: archiveURL.appendingPathComponent(entry.filename), bytes: entry.bytes
                        ))
        }
    }

    static func trashStoredCopy(of song: LibrarySong) throws {
        let folder = song.url.deletingLastPathComponent().standardizedFileURL.path
        guard [directory, archiveDirectory, importDirectory(for: .youtube)]
            .contains(where: { $0.standardizedFileURL.path == folder }) else {
            throw CutError.message("This file is outside the Cut music library.")
        }
        let files = FileManager.default
        if files.fileExists(atPath: song.url.path) {
            try files.trashItem(at: song.url, resultingItemURL: nil)
        }
    }

    static func ensureLocal(_ song: LibrarySong, session: URLSession = .shared) async throws {
        guard let download = song.download, !song.isLocal else { return }
        let request = URLRequest(url: download.url, timeoutInterval: 45)
        let (temporary, response) = try await session.download(for: request)
        let files = FileManager.default
        defer { try? files.removeItem(at: temporary) }
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              (try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) == download.bytes else {
            throw CutError.message("Internet Archive returned an incomplete file. Try downloading again.")
        }
        try Task.checkCancellation()
        let folder = song.url.deletingLastPathComponent()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let staged = folder.appendingPathComponent(".\(UUID().uuidString).mp3")
        defer { try? files.removeItem(at: staged) }
        try files.moveItem(at: temporary, to: staged)
        _ = try await MusicSource(song: localSong(staged))
        try Task.checkCancellation()
        if song.isLocal { return }

        if files.fileExists(atPath: song.url.path) {
            _ = try files.replaceItemAt(song.url, withItemAt: staged)
        } else {
            do {
                try files.moveItem(at: staged, to: song.url)
            } catch where song.isLocal {}
        }
    }

    static func imported(from source: ImportSource = .personal) throws -> [LibrarySong] {
        let files = FileManager.default
        let folder = importDirectory(for: source)
        guard files.fileExists(atPath: folder.path) else { return [] }
        return try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentTypeKey],
                                             options: [.skipsHiddenFiles])
            .filter { (try? $0.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .audio)) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { localSong($0, from: source) }
    }

    static func importFile(_ url: URL, from source: ImportSource = .personal) async throws -> LibrarySong {
        _ = try await MusicSource(song: localSong(url, from: source))
        let files = FileManager.default
        let folder = importDirectory(for: source)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let basename = url.deletingPathExtension().lastPathComponent
        let suffix = url.pathExtension
        var destination = folder.appendingPathComponent(url.lastPathComponent)
        if url.standardizedFileURL == destination.standardizedFileURL { return localSong(destination, from: source) }

        var index = 2
        while files.fileExists(atPath: destination.path) {
            destination = folder.appendingPathComponent("\(basename) (\(index))").appendingPathExtension(suffix)
            index += 1
        }
        let staged = folder.appendingPathComponent(".\(UUID().uuidString).part")
        defer { try? files.removeItem(at: staged) }
        try files.copyItem(at: url, to: staged)
        try files.moveItem(at: staged, to: destination)
        return localSong(destination, from: source)
    }

    private static func localSong(_ url: URL, from source: ImportSource = .personal) -> LibrarySong {
        let youtube = source == .youtube
        return LibrarySong(title: url.deletingPathExtension().lastPathComponent, artist: "",
                           style: youtube ? "YouTube Audio Library" : "Local File",
                           source: youtube ? youtubeAudioLibrary : nil, license: nil, url: url)
    }
}
