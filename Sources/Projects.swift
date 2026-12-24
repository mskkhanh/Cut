import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ProjectMedia: Codable {
    var id = UUID()
    let fileName: String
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
    let id: UUID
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
    let landscapeRecording: Bool
    let timelineZoom: Double
    let playhead: Double
    let exportFolder: URL?
    var podcast: Podcast?
    /// Older projects have rough word times.
    var captionsAligned: Bool?
}

struct ProjectSummary: Identifiable {
    let id: UUID
    let name: String
    let updatedAt: Date
    let thumbnail: URL
}

struct ProjectStore: Sendable {
    static let local = Self(directory: URL.moviesDirectory.appendingPathComponent("Cut Projects", isDirectory: true))
    let directory: URL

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

    func importMedia(_ input: URL, into project: UUID) async throws -> ProjectMedia {
        try await Task.detached(priority: .utility) { try copyMedia(input, into: project) }.value
    }

    func save(_ snapshot: ProjectSnapshot) throws {
        let folder = folder(for: snapshot.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(snapshot).write(to: manifest(snapshot.id), options: .atomic)
    }

    func load(_ id: UUID) throws -> ProjectSnapshot {
        let snapshot = try JSONDecoder().decode(ProjectSnapshot.self, from: Data(contentsOf: manifest(id)))
        guard snapshot.version == 1, snapshot.id == id,
              Set(snapshot.recordings.map(\.id)).count == snapshot.recordings.count else {
            throw CutError.message("This project file is invalid or uses a newer format.")
        }
        return snapshot
    }

    func list() throws -> [ProjectSummary] {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return [] }
        return try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .compactMap { entry in
                guard let id = UUID(uuidString: entry.lastPathComponent), let snapshot = try? load(id) else { return nil }
                return ProjectSummary(id: id, name: snapshot.name, updatedAt: snapshot.updatedAt,
                                      thumbnail: thumbnail(for: id))
            }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func writeThumbnail(_ image: CGImage, for project: UUID, replacing: Bool = false) {
        let output = thumbnail(for: project)
        guard replacing || !FileManager.default.fileExists(atPath: output.path),
              let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.83] as CFDictionary)
        CGImageDestinationFinalize(destination)
    }

    func hasThumbnail(for project: UUID) -> Bool {
        FileManager.default.fileExists(atPath: thumbnail(for: project).path)
    }

    private func thumbnail(for id: UUID) -> URL { folder(for: id).appendingPathComponent("thumbnail.jpg") }
    private func manifest(_ id: UUID) -> URL { folder(for: id).appendingPathComponent("project.json") }
}
