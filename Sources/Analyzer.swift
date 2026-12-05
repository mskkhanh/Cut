import Foundation
import Metal

struct Analysis: Sendable {
    let speech: [Span]
    let captions: [Caption]
    let proofreader: VietnameseProofreader
}

enum Analyzer {
    static func run(
        _ source: SourceVideo, resources: URL,
        speechReady: @escaping @Sendable ([Span]) async -> Void = { _ in },
        report: @escaping @Sendable (String) async -> Void
    ) async throws -> Analysis {
        try Task.checkCancellation()
        let proofreader = try VietnameseProofreader(dictionary: resources.appendingPathComponent("vi.dic"))
        guard source.audio != nil else {
            await speechReady([])
            return Analysis(speech: [], captions: [], proofreader: proofreader)
        }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Cut-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let wave = folder.appendingPathComponent("audio.wav")
        await report("Reading audio…")
        try source.makeWave(at: wave)
        let length = try wave.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard length > 44 else {
            await speechReady([])
            return Analysis(speech: [], captions: [], proofreader: proofreader)
        }

        await report("Detecting speech…")
        let vadModel = resources.appendingPathComponent("ggml-silero-v5.1.2.bin")
        let helpers = resources.deletingLastPathComponent().appendingPathComponent("Helpers")
        let vad = try await execute(helpers.appendingPathComponent("whisper-vad-speech-segments"), arguments: [
            "-vm", vadModel.path, "-f", wave.path, "-vt", "0.42",
            "--vad-min-speech-duration-ms", "120", "-vp", "0", "-np"
        ], in: folder)
        let pattern = /Speech segment \d+: start = ([\d.]+), end = ([\d.]+)/
        guard vad.contains("Detected ") else {
            throw CutError.message("Could not read speech detection results.")
        }
        let speech = vad.matches(of: pattern).compactMap { match -> Span? in
            guard let start = Double(match.1), let end = Double(match.2) else { return nil }
            return Span(start: start / 100, end: end / 100).intersection(source.bounds)
        }
        await speechReady(speech)
        try Task.checkCancellation()
        guard !speech.isEmpty else { return Analysis(speech: [], captions: [], proofreader: proofreader) }

        await report("Transcribing Vietnamese…")
        let windows = recognitionWindows(speech, inside: source.bounds)
        let jobs = try windows.enumerated().map { index, span -> Job in
            let piece = windows.count == 1 ? wave : folder.appendingPathComponent("audio-\(index).wav")
            let offset = windows.count == 1 ? 0 : try SpeechWave.copy(span: span, from: wave, to: piece, length: length)
            return Job(wave: piece, offset: offset, prefix: folder.appendingPathComponent("captions-\(index)"))
        }
        let executable = helpers.appendingPathComponent("whisper-cli")
        let model = resources.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin")
        let threads = min(6, ProcessInfo.processInfo.activeProcessorCount)
        var arguments = ["-m", model.path, "-l", "vi", "-ojf",
                         "-ml", "1", "-sow", "-sns", "-t", String(threads)]
        let firstPass = ["-bs", "5"] + jobs.flatMap { ["-f", $0.wave.path, "-of", $0.prefix.path] }
        if MTLCreateSystemDefaultDevice()?.makeBuffer(length: 4096) == nil { arguments.append("-ng") }
        do {
            _ = try await execute(executable, arguments: arguments + firstPass, in: folder)
        } catch where !arguments.contains("-ng") && !(error is CancellationError) {
            await report("Transcribing Vietnamese on CPU…")
            arguments.append("-ng")
            _ = try await execute(executable, arguments: arguments + firstPass, in: folder)
        }

        var primary = try jobs.flatMap {
            try decode($0.prefix, offset: $0.offset, within: source.bounds, speech: speech, proofreader: proofreader)
        }

        await report("Checking Vietnamese spelling and diacritics…")
        let ending: Job?
        if crowdedEnding(primary, end: source.bounds.end), source.bounds.duration > 8 {
            let waveTail = folder.appendingPathComponent("ending.wav")
            let range = Span(start: source.bounds.end - 8, end: source.bounds.end)
            let offset = try SpeechWave.copy(span: range, from: wave, to: waveTail, length: length)
            ending = Job(wave: waveTail, offset: offset, prefix: folder.appendingPathComponent("ending"))
        } else {
            ending = nil
        }

        var secondJobs = jobs
        if let ending { secondJobs.append(ending) }
        let secondPass = ["-bs", "1", "-bo", "1", "-mc", "0", "-nf"]
            + secondJobs.flatMap { ["-f", $0.wave.path, "-of", $0.reviewPrefix.path] }
        _ = try await execute(executable, arguments: arguments + secondPass, in: folder)
        var secondary = try jobs.flatMap {
            try decode($0.reviewPrefix, offset: $0.offset, within: source.bounds, speech: speech, proofreader: proofreader)
        }
        if let ending {
            let isolated = try decode(ending.reviewPrefix, offset: ending.offset, within: source.bounds,
                                      speech: speech, proofreader: proofreader)
            primary = confirmEnding(primary, against: isolated, end: source.bounds.end)
            secondary = confirmEnding(secondary, against: isolated, end: source.bounds.end)
        }
        let captions = reconcile(proofreader.reviewPhrases(primary), with: proofreader.reviewPhrases(secondary))
        return Analysis(speech: speech, captions: captions, proofreader: proofreader)
    }

    private static func crowdedEnding(_ captions: [Caption], end: Double) -> Bool {
        let tail = captions.suffix(24).filter { end - $0.span.start <= 1.4 }
        return tail.indices.dropLast(6).contains { index in
            tail[index + 6].span.start - tail[index].span.start < 0.27
        }
    }

    static func confirmEnding(_ captions: [Caption], against isolated: [Caption], end: Double) -> [Caption] {
        // Dropping a trailing burst requires agreement on the spoken words just before it.
        // The short re-listen has no text context from earlier in the video.
        guard crowdedEnding(captions, end: end), !crowdedEnding(isolated, end: end) else { return captions }
        let matchingWords = 4
        let anchor = isolated.suffix(matchingWords)
        guard anchor.count == matchingWords, let confirmedEnd = anchor.last?.span.end else { return captions }
        let key = anchor.map { $0.text.lowercased() }
        for last in captions.indices.suffix(24).reversed() where last >= matchingWords - 1 {
            let first = last - matchingWords + 1
            let match = captions[first...last]
            guard abs(captions[last].span.end - confirmedEnd) <= 0.72,
                  match.map({ $0.text.lowercased() }) == key,
                  crowdedEnding(Array(captions.suffix(from: last + 1)), end: end) else { continue }
            var verified = Array(captions[...last])
            verified[last].span.end = max(verified[last].span.end, min(confirmedEnd, end))
            return verified
        }
        return captions
    }

    private struct Job {
        let wave: URL
        let offset: Double
        let prefix: URL
        var reviewPrefix: URL { prefix.appendingPathExtension("review") }
    }

    private static func recognitionWindows(_ speech: [Span], inside bounds: Span) -> [Span] {
        // Keep context across ordinary breathing and restart recognition after long gaps.
        let padding = 0.34
        var windows: [Span] = []
        for span in speech {
            if let last = windows.indices.last, span.start - (windows[last].end - padding) < 1.25 {
                windows[last].end = max(windows[last].end, min(bounds.end, span.end + padding))
            } else {
                windows.append(Span(start: max(bounds.start, span.start - padding), end: min(bounds.end, span.end + padding)))
            }
        }
        return windows
    }

    static func reconcile(_ primary: [Caption], with secondary: [Caption]) -> [Caption] {
        if primary.isEmpty {
            return secondary.map { caption in
                var flagged = caption
                flagged.needsReview = true
                return flagged
            }
        }
        let difference = secondary.map { $0.text.lowercased() }.difference(from: primary.map { $0.text.lowercased() })
        var reviewed = primary
        for case .remove(let index, _, _) in difference.removals {
            reviewed[index].needsReview = true
            let caption = primary[index]
            if let alternative = secondary.first(where: {
                $0.confidence >= 0.65 && $0.span.intersection(caption.span) != nil
                    && VietnameseProofreader.withoutAccents($0.text.lowercased())
                    == VietnameseProofreader.withoutAccents(caption.text.lowercased())
                    && $0.text.lowercased() != caption.text.lowercased()
            })?.text, !reviewed[index].suggestions.contains(alternative) {
                reviewed[index].suggestions.insert(alternative, at: 0)
            }
        }
        for case .insert(let index, _, _) in difference.insertions where secondary[index].confidence >= 0.65 {
            let start = secondary[index].span.start
            if let nearest = reviewed.indices.min(by: {
                abs(reviewed[$0].span.start - start) < abs(reviewed[$1].span.start - start)
            }) {
                reviewed[nearest].needsReview = true
            }
        }
        return reviewed
    }

    private static func decode(_ prefix: URL, offset: Double, within bounds: Span, speech: [Span],
                               proofreader: VietnameseProofreader) throws -> [Caption] {
        let bytes = try Data(contentsOf: prefix.appendingPathExtension("json"))
        // JSON can contain split byte-level Whisper tokens. Repair UTF-8 for token
        // metadata, while the segment text already contains the joined bytes.
        let decoded = try JSONDecoder().decode(
            WhisperDocument.self, from: Data(String(decoding: bytes, as: UTF8.self).utf8)
        )
        var captions: [Caption] = []
        for segment in decoded.transcription {
            let words = segment.text.split(whereSeparator: \.isWhitespace)
            guard !words.isEmpty else { continue }
            let start = offset + Double(segment.offsets.from) / 1_000
            let end = max(start + 0.06, offset + Double(segment.offsets.to) / 1_000)
            let step = (end - start) / Double(words.count)
            let probabilities = (segment.tokens ?? []).filter { !$0.text.hasPrefix("[_") }.map(\.p)
            let confidence = probabilities.isEmpty ? 1 : probabilities.reduce(0, +) / Double(probabilities.count)

            for (index, word) in words.enumerated() {
                let text = String(word).trimmingCharacters(in: .punctuationCharacters.union(.symbols))
                guard !text.isEmpty else { continue }
                let span = Span(start: start + Double(index) * step, end: start + Double(index + 1) * step)
                guard let clipped = span.intersection(bounds),
                      speech.contains(where: { span.end > $0.start - 0.32 && span.start < $0.end + 0.32 }) else {
                    continue
                }
                captions.append(proofreader.review(Caption(text: text, span: clipped, confidence: confidence)))
            }
        }

        // Leave a single caption active even if adjacent recognition boundaries overlap.
        captions.sort { $0.span.start < $1.span.start }
        for index in captions.indices.dropLast() {
            let next = captions[index + 1].span.start
            captions[index].span.end = max(captions[index].span.start + 0.01, min(captions[index].span.end, next))
        }
        return captions
    }

    private static func execute(_ program: URL, arguments: [String], in folder: URL) async throws -> String {
        try Task.checkCancellation()
        let outURL = folder.appendingPathComponent("stdout.log")
        let errURL = folder.appendingPathComponent("stderr.log")
        try Data().write(to: outURL)
        try Data().write(to: errURL)
        let output = try FileHandle(forWritingTo: outURL)
        let errors = try FileHandle(forWritingTo: errURL)
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardOutput = output
        process.standardError = errors
        defer {
            try? output.close()
            try? errors.close()
        }
        try process.run()
        do {
            while process.isRunning {
                try await Task.sleep(for: .milliseconds(70))
            }
            try Task.checkCancellation()
        } catch {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw error
        }
        let stderr = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
        guard process.terminationStatus == 0 else {
            let reason = stderr.split(whereSeparator: \.isNewline).suffix(3).joined(separator: "\n")
            throw CutError.message("Speech recognition stopped (\(process.terminationStatus)).\n\(reason)")
        }
        return try String(contentsOf: outURL, encoding: .utf8)
    }

    private struct WhisperDocument: Decodable {
        var transcription: [Segment]
        struct Segment: Decodable {
            var text: String
            var offsets: Offsets
            var tokens: [Token]?
        }
        struct Offsets: Decodable {
            var from: Int
            var to: Int
        }
        struct Token: Decodable {
            var text: String
            var p: Double
        }
    }
}
