import AVFoundation
import Foundation

struct ClonedVoice: Identifiable, Hashable, Sendable {
    let folder: URL
    let name: String

    var id: String { folder.lastPathComponent }
    var sample: URL { folder.appendingPathComponent("sample.wav") }
    /// What is said in the sample. The model needs it word for word.
    var words: URL { folder.appendingPathComponent("words.txt") }
}

/// A sample that is ready, with the words Cut heard in it. It becomes a voice once they are checked.
struct VoiceDraft: Equatable, Sendable {
    fileprivate let folder: URL
    let words: String

    var sample: URL { folder.appendingPathComponent("sample.wav") }
}

/// Where Cut keeps the speech engine, the cloned voices and the finished readings.
struct VoiceStore: Sendable {
    let support: URL
    let output: URL

    static let local = Self(
        support: URL.applicationSupportDirectory.appendingPathComponent("Cut/Voice", isDirectory: true),
        output: URL.moviesDirectory.appendingPathComponent("Cut Voice", isDirectory: true)
    )

    /// The number changes when setup.sh installs something different.
    var engine: URL { support.appendingPathComponent("Engine-2", isDirectory: true) }
    var hasEngine: Bool { FileManager.default.fileExists(atPath: engine.path) }
    private var voicesFolder: URL { support.appendingPathComponent("Voices", isDirectory: true) }

    func voices() -> [ClonedVoice] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: voicesFolder, includingPropertiesForKeys: nil,
                                                                   options: .skipsHiddenFiles)) ?? []
        return folders.compactMap { folder in
            guard let name = try? String(contentsOf: folder.appendingPathComponent("name.txt"), encoding: .utf8)
            else { return nil }
            let voice = ClonedVoice(folder: folder, name: name)
            return FileManager.default.fileExists(atPath: voice.words.path) ? voice : nil
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Takes the best 20 seconds of speech from an audio or video file and writes down the words.
    func prepareSample(from recording: URL) async throws -> VoiceDraft {
        let files = FileManager.default
        let folder = URL.temporaryDirectory.appendingPathComponent("Cut-voice-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            let speech = folder.appendingPathComponent("speech.wav")
            try await Self.extractSpeech(from: recording, to: speech)
            let draft = VoiceDraft(folder: folder, words: "")
            try await run("sample", [speech.path, draft.sample.path])
            return VoiceDraft(folder: folder, words: try await Self.transcribe(draft.sample, in: folder))
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    func discard(_ draft: VoiceDraft) {
        try? FileManager.default.removeItem(at: draft.folder)
    }

    func save(_ draft: VoiceDraft, named name: String, words: String) throws -> ClonedVoice {
        let files = FileManager.default
        try files.createDirectory(at: voicesFolder, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let staged = voicesFolder.appendingPathComponent(".\(id)", isDirectory: true)
        try files.createDirectory(at: staged, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staged) }
        let unfinished = ClonedVoice(folder: staged, name: name)
        try files.copyItem(at: draft.sample, to: unfinished.sample)
        try words.write(to: unfinished.words, atomically: true, encoding: .utf8)
        try name.write(to: staged.appendingPathComponent("name.txt"), atomically: true, encoding: .utf8)
        let folder = voicesFolder.appendingPathComponent(id, isDirectory: true)
        try files.moveItem(at: staged, to: folder)
        discard(draft)
        return ClonedVoice(folder: folder, name: name)
    }

    private static func whisperFiles() throws -> (cli: URL, model: URL) {
        let resources = try package().deletingLastPathComponent()
        return (resources.deletingLastPathComponent().appendingPathComponent("Helpers/whisper-cli"),
                resources.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin"))
    }

    private static func transcribe(_ sample: URL, in folder: URL) async throws -> String {
        let whisper = try whisperFiles()
        let output = folder.appendingPathComponent("heard")
        try await VoiceProcess.run(
            whisper.cli, ["-m", whisper.model.path, "-l", "auto", "-nt", "-np", "-otxt", "-of", output.path, "-f", sample.path]
        ) { _ in }
        return try String(contentsOf: output.appendingPathExtension("txt"), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func trash(_ voice: ClonedVoice) throws {
        try FileManager.default.trashItem(at: voice.folder, resultingItemURL: nil)
    }

    /// Reads the text into a new file and returns it.
    func read(_ text: String, with voice: ClonedVoice, format: VoiceFormat, pace: VoicePace,
              progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: output, withIntermediateDirectories: true)
        let staged = output.appendingPathComponent(".\(UUID().uuidString).\(format.rawValue)")
        let script = URL.temporaryDirectory.appendingPathComponent("Cut-voice-\(UUID().uuidString).txt")
        defer {
            try? files.removeItem(at: staged)
            try? files.removeItem(at: script)
        }
        try text.write(to: script, atomically: true, encoding: .utf8)
        let whisper = try Self.whisperFiles()
        try await run("speak", [voice.sample.path, voice.words.path, script.path, staged.path, pace.rawValue,
                                whisper.cli.path, whisper.model.path], progress: progress)
        let name = Self.title(of: text)
        var result = output.appendingPathComponent(name).appendingPathExtension(format.rawValue)
        var index = 2
        while files.fileExists(atPath: result.path) {
            result = output.appendingPathComponent("\(name) (\(index))").appendingPathExtension(format.rawValue)
            index += 1
        }
        try files.moveItem(at: staged, to: result)
        return result
    }

    func readings() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: [.creationDateKey],
                                                                 options: .skipsHiddenFiles)) ?? []
        return files.filter { VoiceFormat(rawValue: $0.pathExtension.lowercased()) != nil }
            .map { ($0, (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let package = try Self.package()
        try await VoiceProcess.run(URL(fileURLWithPath: "/bin/bash"),
                                   [package.appendingPathComponent("setup.sh").path, engine.path, package.path],
                                   progress: progress)
    }

    private func run(_ command: String, _ arguments: [String],
                     progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        try await VoiceProcess.run(engine.appendingPathComponent("python/bin/python3"),
                                   ["-I", Self.package().appendingPathComponent("voice.py").path, command, engine.path]
                                       + arguments, progress: progress)
    }

    private static func package() throws -> URL {
        // The tests run outside the app and name the folder themselves.
        if let path = ProcessInfo.processInfo.environment["CUT_VOICE_PACKAGE"] { return URL(fileURLWithPath: path) }
        guard let folder = Bundle.main.resourceURL?.appendingPathComponent("Voice", isDirectory: true),
              FileManager.default.fileExists(atPath: folder.path) else {
            throw CutError.message("The voice files are missing from Cut.")
        }
        return folder
    }

    /// The first words of the text, safe to use as a file name.
    static func title(of text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first { !$0.allSatisfy(\.isWhitespace) } ?? ""
        let words = line.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters))
            .joined(separator: " ").split(separator: " ")
        var title = ""
        for word in words where title.count + word.count < 48 {
            title += (title.isEmpty ? "" : " ") + word
        }
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: " .,;!?…"))
        return title.isEmpty ? "Voice" : title
    }

    /// Mono 48 kHz sound from the first two minutes of an audio or video file.
    static func extractSpeech(from file: URL, to output: URL) async throws {
        let asset = AVURLAsset(url: file)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw CutError.message("This file has no audio track.")
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ]
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(value: 120, timescale: 1))
        let samples = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(samples)
        let audio = try AVAudioFile(forWriting: output, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
        guard reader.startReading() else { throw reader.error ?? CutError.message("Cut could not read this audio.") }
        while let sample = samples.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let count = CMSampleBufferGetNumSamples(sample)
            guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat,
                                                           frameCapacity: AVAudioFrameCount(count)) else { continue }
            buffer.frameLength = AVAudioFrameCount(count)
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count),
                                                               into: buffer.mutableAudioBufferList) == noErr else {
                throw CutError.message("Cut could not read this audio.")
            }
            try audio.write(from: buffer)
        }
        if reader.status == .failed { throw reader.error ?? CutError.message("Cut could not read this audio.") }
    }
}

enum VoiceFormat: String, CaseIterable {
    case mp3, wav
}

/// A podcast is read a little slower, with longer pauses.
enum VoicePace: String, CaseIterable {
    case podcast, normal

    var title: String { self == .podcast ? "Podcast Pace" : "Normal Pace" }
}

enum VoiceTextSize {
    enum Change { case smaller, larger, reset }

    static let key = "voiceTextSize"
    static let standard = 18
    static let limits = 12...36

    static func restored(_ saved: Int) -> Int {
        min(max(saved, limits.lowerBound), limits.upperBound)
    }

    static func changed(_ saved: Int, by change: Change) -> Int {
        let size = restored(saved)
        switch change {
        case .smaller: return restored(size - 2)
        case .larger: return restored(size + 2)
        case .reset: return standard
        }
    }
}

/// Runs one engine command. Cancelling the task or quitting Cut stops the process.
enum VoiceProcess {
    private static let running = Running()

    static func stopAll() { running.stopAll() }

    static func run(_ program: URL, _ arguments: [String], progress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        // A long text takes hours, so the Mac must not fall asleep.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Creating a voice recording")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        process.qualityOfService = .userInitiated
        let output = Pipe(), errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        let finished = AsyncStream<Void> { stream in
            process.terminationHandler = { _ in stream.finish() }
        }
        try process.run()
        running.insert(process)
        defer { running.remove(process) }
        // Both pipes are read to the end, so the process never waits for Cut.
        async let message = Self.lines(of: errors) { _ in }
        async let reported = Self.lines(of: output) { line in
            let words = line.split(separator: " ")
            if words.count == 3, words[0] == "PROGRESS", let done = Double(words[1]), let total = Double(words[2]), total > 0 {
                progress(done / total)
            }
        }
        await withTaskCancellationHandler {
            for await _ in finished {}
        } onCancel: {
            process.terminate()
        }
        // `finished` ends early when the task is cancelled.
        process.waitUntilExit()
        _ = await reported
        let reason = await message
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else {
            throw CutError.message(reason ?? "The voice engine stopped (\(process.terminationStatus)).")
        }
    }

    /// Reports each line as soon as it is written, and returns the last one.
    /// `FileHandle.bytes` holds the lines back until the process ends.
    private static func lines(of pipe: Pipe, receive: @escaping @Sendable (String) -> Void) async -> String? {
        let chunks = AsyncStream<Data> { stream in
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    stream.finish()
                } else {
                    stream.yield(data)
                }
            }
        }
        return await Task.detached {
            var last: String?, rest = Data()
            func report(_ line: Data) {
                let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .newlines)
                guard !text.isEmpty else { return }
                receive(text)
                last = text
            }
            for await chunk in chunks {
                rest.append(chunk)
                while let end = rest.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                    report(rest[rest.startIndex..<end])
                    rest = Data(rest[rest.index(after: end)...])
                }
            }
            report(rest)
            return last
        }.value
    }

    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var processes: Set<Process> = []

        func insert(_ process: Process) { lock.withLock { _ = processes.insert(process) } }
        func remove(_ process: Process) { lock.withLock { _ = processes.remove(process) } }
        func stopAll() { lock.withLock { processes.forEach { $0.terminate() } } }
    }
}
