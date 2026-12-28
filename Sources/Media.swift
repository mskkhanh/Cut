import AVFoundation
import Foundation

struct SourceVideo: @unchecked Sendable {
    let url: URL
    let asset: AVURLAsset
    let video: AVAssetTrack
    let audio: AVAssetTrack?
    let audioRange: CMTimeRange?
    let bounds: Span
    let size: CGSize
    let transform: CGAffineTransform
    let frameRate: Float

    var originalOutputDimensions: CGSize {
        let oriented = CGRect(origin: .zero, size: size).applying(transform).standardized.size
        // The H.264 export needs even pixel dimensions.
        return CGSize(width: max(2, (oriented.width / 2).rounded(.up) * 2),
                      height: max(2, (oriented.height / 2).rounded(.up) * 2))
    }

    init(url: URL) async throws {
        let asset = AVURLAsset(url: url)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw CutError.message("This file has no video track.")
        }
        async let videoRange = video.load(.timeRange)
        async let transform = video.load(.preferredTransform)
        async let naturalSize = video.load(.naturalSize)
        async let nominalRate = video.load(.nominalFrameRate)
        let (range, orientation, size, rate) = try await (videoRange, transform, naturalSize, nominalRate)
        guard range.duration.seconds.isFinite, range.duration.seconds > 0,
              range.start.seconds.isFinite, size.width > 0, size.height > 0 else {
            throw CutError.message("Cut could not read the video size or duration.")
        }

        self.url = url
        self.asset = asset
        self.video = video
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        self.audio = audio
        audioRange = try await audio?.load(.timeRange)
        bounds = Span(start: range.start.seconds, end: range.end.seconds)
        self.size = size
        self.transform = orientation
        frameRate = rate
    }

    func makeWave(at output: URL) throws {
        guard let audio, let audioRange else { return }
        let sampleRate = SpeechWave.sampleRate
        let start = max(0, min(audioRange.start.seconds, bounds.start))
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 60_000),
            end: CMTime(seconds: bounds.end, preferredTimescale: 60_000)
        )
        let trackOutput = AVAssetReaderTrackOutput(track: audio, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput) else {
            throw CutError.message("Cut could not open the audio track.")
        }
        reader.add(trackOutput)
        guard reader.startReading() else {
            throw reader.error ?? CutError.message("Could not read the audio.")
        }

        try Data(repeating: 0, count: 44).write(to: output)
        let file = try FileHandle(forWritingTo: output)
        defer { try? file.close() }
        try file.seek(toOffset: 44)
        var offset = 0
        let silence = Data(repeating: 0, count: 32_768)

        while let sample = trackOutput.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let stamp = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let byteCount = CMBlockBufferGetDataLength(block)
            guard stamp.isFinite, byteCount > 0 else { continue }
            let position = Int((stamp * Double(sampleRate)).rounded()) * 2
            guard position <= Int(UInt32.max) - byteCount - 36 else {
                reader.cancelReading()
                throw CutError.message("This audio is too long for Cut to analyze.")
            }

            // Preserve offsets and discontinuities so analysis uses the original video clock.
            if position - offset > 16 {
                var missing = position - offset
                while missing > 0 {
                    let count = min(missing, silence.count)
                    try file.write(contentsOf: silence.prefix(count))
                    missing -= count
                }
                offset = position
            }
            let trim = position < offset - 16 ? min(offset - position, byteCount) : 0
            guard trim < byteCount else { continue }
            var data = Data(count: byteCount - trim)
            let status = data.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: trim, dataLength: bytes.count,
                                           destination: bytes.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else {
                throw CutError.message("Could not read an audio segment.")
            }
            try file.write(contentsOf: data)
            offset += data.count
        }
        if let error = reader.error { throw error }

        try file.seek(toOffset: 0)
        try file.write(contentsOf: SpeechWave.header(byteCount: offset))
    }
}

enum SpeechWave {
    static let sampleRate = 16_000
    static let bytesPerSecond = sampleRate * 2

    static func header(byteCount: Int) -> Data {
        var header = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ number: T) {
            var order = number.littleEndian
            Swift.withUnsafeBytes(of: &order) { header.append(contentsOf: $0) }
        }
        append(UInt32(36 + byteCount))
        header.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(sampleRate))
        append(UInt32(bytesPerSecond))
        append(UInt16(2))
        append(UInt16(16))
        header.append(contentsOf: "data".utf8)
        append(UInt32(byteCount))
        return header
    }

    static func copy(span: Span, from source: URL, to destination: URL, length: Int) throws -> Double {
        let start = max(0, Int(span.start * Double(sampleRate))) * 2
        let end = min(length - 44, Int(ceil(span.end * Double(sampleRate))) * 2)
        guard end > start else { throw CutError.message("The speech segment has no audio data.") }
        let reading = try FileHandle(forReadingFrom: source)
        defer { try? reading.close() }
        try reading.seek(toOffset: UInt64(start + 44))
        var remaining = end - start
        try header(byteCount: remaining).write(to: destination)
        let writing = try FileHandle(forWritingTo: destination)
        defer { try? writing.close() }
        try writing.seek(toOffset: 44)
        while remaining > 0 {
            guard let bytes = try reading.read(upToCount: min(remaining, 256_000)), !bytes.isEmpty else {
                throw CutError.message("The audio ended during a speech segment.")
            }
            try writing.write(contentsOf: bytes)
            remaining -= bytes.count
        }
        return Double(start) / Double(bytesPerSecond)
    }
}

struct TimelineThumbnail: Sendable {
    let time: Double
    let image: CGImage
}

extension SourceVideo {
    func makeProjectThumbnail() async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 360)
        let time = CMTime(seconds: bounds.start + min(2, bounds.duration * 0.25), preferredTimescale: 600)
        return try? await generator.image(at: time).image
    }

    func makeThumbnails() async -> [TimelineThumbnail] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 168, height: 140)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.35, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        let count = Int(min(48, max(1, ceil(bounds.duration / 2.5))))
        let times = (0..<count).map { index in
            CMTime(seconds: bounds.start + bounds.duration * (Double(index) + 0.5) / Double(count),
                   preferredTimescale: 60_000)
        }
        var thumbnails: [TimelineThumbnail] = []
        for await result in generator.images(for: times) {
            guard !Task.isCancelled else { break }
            if case .success(let requested, let image, _) = result {
                thumbnails.append(TimelineThumbnail(time: requested.seconds, image: image))
            }
        }
        return thumbnails.sorted { $0.time < $1.time }
    }
}
