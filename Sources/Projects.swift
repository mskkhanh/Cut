import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ProjectMedia: Codable {
    var id = UUID()
    let fileName: String
    var recordedInCut: Bool?
}

struct ProjectExport: Codable, Equatable, Sendable {
    let url: URL
    let size: Int64
    let modifiedAt: Date

    init?(_ url: URL) {
        let url = url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent)
        guard let attributes = Self.fileAttributes(url), let size = attributes[.size] as? NSNumber,
              let date = attributes[.modificationDate] as? Date else { return nil }
        self.url = url
        self.size = size.int64Value
        modifiedAt = date
    }

    static func fileAttributes(_ url: URL) -> [FileAttributeKey: Any]? {
        guard url.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        return attributes
    }
}

struct ProjectSnapshot: Codable {
    struct Recording: Codable {
        let id: UUID
        let media: ProjectMedia
        let start: Double
        let edits: VideoEdits
    }

    struct Audio: Codable {
        let id: UUID
        let media: ProjectMedia
        let song: LibrarySong
        let start: Double
        let length: Double
        let volume: Double
    }

    struct Podcast: Codable {
        let voice: String
        let avatar: ProjectMedia?
        let picture: ProjectMedia?
        let pictureTitle: String?
        var layout: PodcastLayout?
    }

    var version = 1
    var id: UUID
    let name: String
    let primary: ProjectMedia
    let sourceDirectory: URL
    var updatedAt = Date()
    let video: VideoEdits
    let placements: [VideoPlacement]
    let recordings: [Recording]
    let music: [Audio]
    let settings: PresetSettings
    let appliedPauseThreshold: Double?
    let speech: [Span]?
    let captions: [Caption]
    let primaryCaptionReady: Bool
    let transcribedRecordings: Set<UUID>
    let originalRecording: Bool
    let timelineZoom: Double
    let playhead: Double
    let exportFolder: URL?
    var podcast: Podcast?
    /// Older projects have rough word times.
    var captionsAligned: Bool?
    var customName: String?
    var exports: [ProjectExport]?
    var trackLayout: VideoTrackLayout?

    var displayName: String {
        customName ?? podcast.map { $0.layout?.projectTitle ?? $0.voice } ?? name
    }
}

struct ProjectSummary: Identifiable {
    let id: UUID
    let name: String
    let updatedAt: Date
    let thumbnail: URL
}

struct ProjectDeletion {
    let id: UUID
    let name: String
    let recordings: [URL]
    let exports: [URL]

    var message: String {
        func describe(_ files: [URL], _ singular: String, _ plural: String) -> String {
            let count = "\(files.count) \(files.count == 1 ? singular : plural)"
            return (1...3).contains(files.count) ? count + " (" + files.map(\.lastPathComponent).joined(separator: ", ") + ")" : count
        }
        var parts = ["The project"]
        if !recordings.isEmpty { parts.append(describe(recordings, "original recording", "original recordings")) }
        if !exports.isEmpty { parts.append(describe(exports, "exported file", "exported files")) }
        return parts.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))) + " will move to the Trash. You can put "
            + (parts.count == 1 ? "it" : "them") + " back from there."
    }
}

struct ProjectStore: Sendable {
    static let local = Self(directory: URL.moviesDirectory.appendingPathComponent("Cut Projects", isDirectory: true))
    let directory: URL
    let recordingsDirectory: URL
    private let trashItem: @Sendable (URL) throws -> Void

    init(directory: URL, recordingsDirectory: URL = RecordingFiles.defaultFolder,
         trashItem: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        self.directory = directory
        self.recordingsDirectory = recordingsDirectory
        self.trashItem = trashItem
    }

    func isRecordingsDirectory(_ directory: URL) -> Bool {
        directory.resolvingSymlinksInPath().path == recordingsDirectory.resolvingSymlinksInPath().path
    }

    func folder(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func mediaURL(_ media: ProjectMedia, in project: UUID) throws -> URL {
        let name = media.fileName
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw CutError.message("This project contains an invalid media filename.")
        }
        return folder(for: project).appendingPathComponent("Media", isDirectory: true)
            .appendingPathComponent(media.id.uuidString, isDirectory: true).appendingPathComponent(name)
    }

    func copyMedia(_ input: URL, into project: UUID) throws -> ProjectMedia {
        let media = ProjectMedia(fileName: input.lastPathComponent)
        let original = input.resolvingSymlinksInPath()
        let output = try mediaURL(media, in: project)
        let parent = output.deletingLastPathComponent()
        let files = FileManager.default
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        do {
            let cloned = original.withUnsafeFileSystemRepresentation { source in
                output.withUnsafeFileSystemRepresentation { destination -> Bool in
                    guard let source, let destination else { return false }
                    return clonefile(source, destination, 0) == 0
                }
            }
            if !cloned { try files.copyItem(at: original, to: output) }
            return media
        } catch {
            try? files.removeItem(at: parent)
            throw error
        }
    }

    func importVideo(_ input: URL, into project: UUID) async throws -> ProjectMedia {
        try await Task.detached(priority: .utility) {
            var media = try copyMedia(input, into: project)
            media.recordedInCut = isRecordingsDirectory(input.deletingLastPathComponent())
                && isRecordingsDirectory(input.resolvingSymlinksInPath().deletingLastPathComponent())
            return media
        }.value
    }

    func save(_ snapshot: ProjectSnapshot) throws {
        let folder = folder(for: snapshot.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write(snapshot, in: folder)
    }

    private func write(_ snapshot: ProjectSnapshot, in folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(snapshot).write(to: folder.appendingPathComponent("project.json"), options: .atomic)
    }

    func load(_ id: UUID) throws -> ProjectSnapshot {
        let snapshot = try JSONDecoder().decode(ProjectSnapshot.self,
            from: Data(contentsOf: folder(for: id).appendingPathComponent("project.json")))
        guard snapshot.version == 1, snapshot.id == id,
              Set(snapshot.recordings.map(\.id)).count == snapshot.recordings.count else {
            throw CutError.message("This project file is invalid or uses a newer format.")
        }
        return snapshot
    }

    func list() throws -> [ProjectSummary] {
        try snapshots().map { snapshot in
            ProjectSummary(id: snapshot.id, name: snapshot.displayName, updatedAt: snapshot.updatedAt,
                           thumbnail: thumbnail(for: snapshot.id))
        }
        .sorted {
            $0.updatedAt == $1.updatedAt ? $0.id.uuidString < $1.id.uuidString : $0.updatedAt > $1.updatedAt
        }
    }

    private func snapshots() throws -> [ProjectSnapshot] {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return [] }
        return try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .compactMap { entry in
                UUID(uuidString: entry.lastPathComponent).flatMap { try? load($0) }
            }
    }

    func rename(_ id: UUID, to text: String) throws -> String? {
        var snapshot = try load(id)
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let customName = name.isEmpty ? nil : name
        if snapshot.customName != customName {
            snapshot.customName = customName
            try save(snapshot)
        }
        return customName
    }

    /// Called off the main thread. Only the completed copy has a project folder name.
    func duplicate(_ id: UUID) throws -> UUID {
        var snapshot = try load(id)
        let projects = try list()
        let names = Set(projects.map { $0.name.lowercased() })
        let base = snapshot.displayName + " copy"
        var name = base, number = 2
        while names.contains(name.lowercased()) {
            name = "\(base) \(number)"
            number += 1
        }
        snapshot.id = UUID()
        snapshot.customName = name
        snapshot.exports = []
        snapshot.updatedAt = max(.now, (projects.first?.updatedAt ?? .distantPast).addingTimeInterval(0.001))

        let files = FileManager.default
        let original = folder(for: id)
        let staging = directory.appendingPathComponent(".copy-\(snapshot.id.uuidString)", isDirectory: true)
        defer { try? files.removeItem(at: staging) }
        let copyError = original.withUnsafeFileSystemRepresentation { source in
            staging.withUnsafeFileSystemRepresentation { destination -> Int32 in
                guard let source, let destination else { return EINVAL }
                let flags = COPYFILE_RECURSIVE | COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_EXCL | COPYFILE_NOFOLLOW
                return copyfile(source, destination, nil, copyfile_flags_t(flags)) == 0 ? 0 : errno
            }
        }
        guard copyError == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(copyError)) }
        try write(snapshot, in: staging)
        try files.moveItem(at: staging, to: folder(for: snapshot.id))
        return snapshot.id
    }

    func deletion(for id: UUID) throws -> ProjectDeletion {
        let snapshot = try load(id)
        let recordings = recordingOriginals(in: snapshot)
        let shared = recordings.isEmpty ? [] : try snapshots().filter { $0.id != id }.flatMap(recordingOriginals)
        let recordingsToTrash = recordings.subtracting(shared).sorted { $0.path < $1.path }
        let projectPath = folder(for: id).resolvingSymlinksInPath().path + "/"
        let exports = Set((snapshot.exports ?? []).compactMap { saved -> URL? in
            guard !saved.url.path.hasPrefix(projectPath), ProjectExport(saved.url) == saved else { return nil }
            return saved.url
        }).subtracting(recordings).sorted { $0.path < $1.path }
        return ProjectDeletion(id: id, name: snapshot.displayName, recordings: recordingsToTrash, exports: exports)
    }

    private func recordingOriginals(in snapshot: ProjectSnapshot) -> Set<URL> {
        // Older inserted recordings came from the recording controller. The primary's source folder was saved.
        var media = snapshot.recordings.map(\.media).filter { $0.recordedInCut != false }
        if snapshot.primary.recordedInCut ?? isRecordingsDirectory(snapshot.sourceDirectory) {
            media.append(snapshot.primary)
        }
        let folder = recordingsDirectory.resolvingSymlinksInPath()
        return Set(media.compactMap { media in
            guard let copy = try? mediaURL(media, in: snapshot.id),
                  let size = ProjectExport.fileAttributes(copy)?[.size] as? NSNumber else { return nil }
            let original = folder.appendingPathComponent(media.fileName)
            return ProjectExport.fileAttributes(original)?[.size] as? NSNumber == size ? original : nil
        })
    }

    func delete(_ confirmed: ProjectDeletion) throws {
        let current = try deletion(for: confirmed.id)
        let approved = Set(confirmed.recordings + confirmed.exports)
        func trash(_ url: URL) -> String? {
            do { try trashItem(url); return nil }
            catch { return "\(url.lastPathComponent) — \(error.localizedDescription)" }
        }
        var failures = (current.recordings + current.exports).filter { approved.contains($0) }.compactMap(trash)
        // Keep the manifest and media copies available for a retry if an original or export fails.
        if failures.isEmpty, let failure = trash(folder(for: confirmed.id)) {
            failures.append("\(current.name) (\(failure))")
        }
        if !failures.isEmpty { throw CutError.message(failures.joined(separator: "\n")) }
    }

    @discardableResult
    func writeThumbnail(_ image: CGImage, for project: UUID, replacing: Bool = false) -> Bool {
        let output = thumbnail(for: project)
        guard replacing || !FileManager.default.fileExists(atPath: output.path),
              let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.83] as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }

    func hasThumbnail(for project: UUID) -> Bool {
        FileManager.default.fileExists(atPath: thumbnail(for: project).path)
    }

    private func thumbnail(for id: UUID) -> URL { folder(for: id).appendingPathComponent("thumbnail.jpg") }
}
