import AVFoundation

/// Reads the edited picture and sound and writes them to an MP4 file.
final class VideoWriter: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let duration: CMTime
    private let picture: Track
    private let sound: Track?

    /// One reader and one writer input. Each is used by one task only.
    private struct Track {
        let reader: AVAssetReader
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
    }

    init(edit: VideoEdit, output: URL) throws {
        duration = edit.asset.duration
        writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let size = edit.video.renderSize
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                // Close to the system's export to the eye, in a much smaller file.
                AVVideoQualityKey: 0.85,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: Int((1 / edit.video.frameDuration.seconds).rounded()),
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
            ],
        ])
        let frames = AVAssetReaderVideoCompositionOutput(videoTracks: edit.asset.tracks(withMediaType: .video), videoSettings: nil)
        frames.videoComposition = edit.video
        picture = try Self.track(edit.asset, frames, video, writer: writer)

        let voices = edit.asset.tracks(withMediaType: .audio)
        if voices.isEmpty {
            sound = nil
        } else {
            let samples = AVAssetReaderAudioMixOutput(audioTracks: voices, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ])
            samples.audioMix = edit.audioMix
            sound = try Self.track(edit.asset, samples, AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 160_000,
            ]), writer: writer)
        }
    }

    private static func track(_ asset: AVAsset, _ output: AVAssetReaderOutput, _ input: AVAssetWriterInput,
                              writer: AVAssetWriter) throws -> Track {
        let reader = try AVAssetReader(asset: asset)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output), writer.canAdd(input) else { throw CutError.message("Could not start MP4 export.") }
        reader.add(output)
        writer.add(input)
        return Track(reader: reader, output: output, input: input)
    }

    func run(progress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        let tracks = [picture, sound].compactMap { $0 }
        guard writer.startWriting() else { throw writer.error ?? CutError.message("Could not start MP4 export.") }
        for track in tracks where !track.reader.startReading() {
            writer.cancelWriting()
            throw track.reader.error ?? CutError.message("Could not start MP4 export.")
        }
        writer.startSession(atSourceTime: .zero)
        do {
            try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await self.copy(self.picture, progress: progress) }
                    if let sound { group.addTask { try await self.copy(sound, progress: nil) } }
                    do { try await group.waitForAll() }
                    catch {
                        // A stopped reader ends the other track too.
                        tracks.forEach { $0.reader.cancelReading() }
                        throw error
                    }
                }
            } onCancel: {
                tracks.forEach { $0.reader.cancelReading() }
            }
            try Task.checkCancellation()
            writer.endSession(atSourceTime: duration)
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? CutError.message("Could not finish the MP4 file.") }
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
    }

    private func copy(_ track: Track, progress: (@Sendable (Double) -> Void)?) async throws {
        var reported = 0.0
        while let sample = track.output.copyNextSampleBuffer() {
            while !track.input.isReadyForMoreMediaData {
                // A full disk stops the writer, and its inputs are then never ready again.
                guard writer.status == .writing else { throw writer.error ?? CutError.message("Could not write the MP4 file.") }
                try await Task.sleep(for: .milliseconds(2))
            }
            guard track.input.append(sample) else { throw writer.error ?? CutError.message("Could not write the MP4 file.") }
            let fraction = CMSampleBufferGetPresentationTimeStamp(sample).seconds / max(duration.seconds, 0.001)
            if let progress, fraction - reported >= 0.002 {
                reported = fraction
                progress(min(1, fraction))
            }
        }
        try Task.checkCancellation()
        guard track.reader.status == .completed else {
            throw track.reader.error ?? CutError.message("Could not read the video.")
        }
        track.input.markAsFinished()
    }
}
