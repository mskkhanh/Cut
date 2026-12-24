import AVFoundation
import Foundation

enum RecordingMode: String, CaseIterable, Identifiable {
    case screen = "Screen"
    case app = "App"
    case webcam = "Webcam"
    case screenWithWebcam = "Screen + Webcam"

    var id: Self { self }
    var includesScreen: Bool { self != .webcam }
    var includesWebcam: Bool { self == .webcam || self == .screenWithWebcam }
}

struct RecordingResult {
    let url: URL
    let size: OutputSize?
}

enum RecordingFiles {
    private static var defaultFolder: URL { URL.moviesDirectory.appendingPathComponent("Cut Recordings", isDirectory: true) }

    static func prepareFolder(_ folder: URL = defaultFolder) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func isScreenRecording(_ url: URL) -> Bool {
        let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        guard url.pathExtension.lowercased() == "mp4",
              parent.path == defaultFolder.standardizedFileURL.resolvingSymlinksInPath().path else { return false }
        return RecordingMode.allCases.contains {
            $0.includesScreen && url.lastPathComponent.hasPrefix($0.rawValue + " ")
        }
    }

    static func destination(mode: RecordingMode, folder: URL? = nil,
                            date: Date = .now) throws -> URL {
        let folder = try prepareFolder(folder ?? defaultFolder)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let title = "\(mode.rawValue) \(formatter.string(from: date))"
        let fileType = mode.includesScreen ? "mp4" : "mov"
        var url = folder.appendingPathComponent(title).appendingPathExtension(fileType)
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) ||
                FileManager.default.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("mp4").path) {
            url = folder.appendingPathComponent("\(title) (\(suffix))").appendingPathExtension(fileType)
            suffix += 1
        }
        return url
    }

    static func finish(_ url: URL, size: OutputSize? = nil) async throws -> RecordingResult {
        let source = try await SourceVideo(url: url)
        if let size {
            let timeline = CutTimeline(source: source.bounds, speech: [], minimumPause: nil)
            let cut = try VideoEdit(source: source, timeline: timeline, captions: [], size: size, framing: .fill)
            let framed = url.deletingPathExtension().appendingPathExtension("mp4")
            try await cut.export(to: framed, replaceExisting: false) { _ in }
            try? FileManager.default.removeItem(at: url)
            return RecordingResult(url: framed, size: size)
        }

        // Older ScreenCaptureKit versions can save the microphone and system sound
        // as two tracks. Cut's editor expects a single primary soundtrack.
        let audio = try await source.asset.loadTracks(withMediaType: .audio)
        if audio.count > 1 { try await combine([(source, audio)], at: url) }
        return RecordingResult(url: url, size: nil)
    }

    static func finishScreen(_ parts: [URL], at url: URL) async throws -> RecordingResult {
        guard parts.count > 1 else {
            return try await finish(parts.first ?? url)
        }
        var clips: [(SourceVideo, [AVAssetTrack])] = []
        for part in parts {
            let source = try await SourceVideo(url: part)
            clips.append((source, try await source.asset.loadTracks(withMediaType: .audio)))
        }
        try await combine(clips, at: url)
        for part in parts where part != url { try? FileManager.default.removeItem(at: part) }
        return RecordingResult(url: url, size: nil)
    }

    private static func combine(_ clips: [(SourceVideo, [AVAssetTrack])], at url: URL) async throws {
        var mixedSound: URL?
        defer { if let mixedSound { try? FileManager.default.removeItem(at: mixedSound) } }
        let composition = AVMutableComposition()
        guard let first = clips.first?.0,
              let picture = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw CutError.message("Could not prepare the recording for edit.")
        }
        picture.preferredTransform = first.transform
        var destination = CMTime.zero
        var audioTracks: [AVMutableCompositionTrack] = []
        var levels: [CMPersistentTrackID: AVMutableAudioMixInputParameters] = [:]
        for (source, tracks) in clips {
            let range = try await source.video.load(.timeRange)
            try picture.insertTimeRange(range, of: source.video, at: destination)
            while audioTracks.count < tracks.count {
                guard let audio = composition.addMutableTrack(withMediaType: .audio,
                                                               preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw CutError.message("Could not create an audio track for the recording.")
                }
                audioTracks.append(audio)
            }
            for (audio, input) in zip(audioTracks, tracks) {
                let available = try await input.load(.timeRange)
                let overlap = range.intersection(available)
                guard overlap.duration > .zero else { continue }
                let position = destination + overlap.start - range.start
                let end = audio.timeRange.end
                if position > end { audio.insertEmptyTimeRange(CMTimeRange(start: end, end: position)) }
                try audio.insertTimeRange(overlap, of: input, at: position)
                let gain = 1 / Float(tracks.count)
                if levels[audio.trackID] == nil {
                    levels[audio.trackID] = AVMutableAudioMixInputParameters(track: audio)
                }
                levels[audio.trackID]?.setVolume(gain, at: position)
            }
            destination = destination + range.duration
        }

        // Mix the sound on its own, then join it to the picture that is already encoded.
        // Encoding the picture again would take minutes for a long call and lose quality.
        if !levels.isEmpty {
            let sound = AVMutableComposition()
            let mix = AVMutableAudioMix()
            mix.inputParameters = try audioTracks.compactMap { track in
                guard let level = levels[track.trackID],
                      let copy = sound.addMutableTrack(withMediaType: .audio, preferredTrackID: track.trackID) else { return nil }
                try copy.insertTimeRange(track.timeRange, of: track, at: track.timeRange.start)
                level.trackID = copy.trackID
                return level
            }
            guard let export = AVAssetExportSession(asset: sound, presetName: AVAssetExportPresetAppleM4A) else {
                throw CutError.message("Could not mix the recording's sound.")
            }
            export.audioMix = mix
            let mixed = url.deletingLastPathComponent().appendingPathComponent(".cut-mix-\(UUID().uuidString).m4a")
            mixedSound = mixed
            try await export.export(to: mixed, as: .m4a)
            for track in audioTracks { composition.removeTrack(track) }
            let asset = AVURLAsset(url: mixed)
            guard let input = try await asset.loadTracks(withMediaType: .audio).first,
                  let track = composition.addMutableTrack(withMediaType: .audio,
                                                          preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw CutError.message("Could not mix the recording's sound.")
            }
            let range = try await input.load(.timeRange)
            try track.insertTimeRange(range.intersection(CMTimeRange(start: .zero, duration: destination)), of: input, at: .zero)
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough),
              export.supportedFileTypes.contains(.mp4) else {
            throw CutError.message("Could not combine the screen recording.")
        }
        let staged = url.deletingLastPathComponent().appendingPathComponent(".cut-mix-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: staged) }
        try await export.export(to: staged, as: .mp4)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: staged)
    }
}
