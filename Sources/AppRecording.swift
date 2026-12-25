import AppKit
import AVFoundation
import ScreenCaptureKit

/// Records the windows of one app, plus the microphone and everything the Mac plays.
///
/// Two streams feed one file. The picture stream only sees the app's windows. The sound
/// stream listens to the whole Mac because call audio can come from a helper process that
/// ScreenCaptureKit does not attribute to the app. It is captured before it reaches the
/// output device, so it is the same with speakers and headphones.
final class AppRecorder: NSObject, SCStreamOutput, SCStreamDelegate, MovieRecorder, @unchecked Sendable {
    private let onEvent: @Sendable (RecordingEvent) -> Void
    private let queue = DispatchQueue(label: "Cut.AppRecording")
    private var writer: MovieWriter?
    @MainActor private var picture: SCStream?
    @MainActor private var sound: SCStream?
    @MainActor private var tasks: [Task<Void, Never>] = []
    @MainActor private var stopping: Task<Void, Error>?
    @MainActor private(set) var completedFiles: [URL] = []

    init(onEvent: @escaping @Sendable (RecordingEvent) -> Void) {
        self.onEvent = onEvent
    }

    @MainActor
    func start(app: NSRunningApplication, area: AppArea?, microphone: Bool, systemAudio: Bool, url: URL) async throws {
        var found = AppScene.current(of: app, area: area)
        if found == nil, area == nil, let bundle = app.bundleURL {
            // The app runs without a visible window. Opening it again brings one back.
            _ = try? await NSWorkspace.shared.openApplication(at: bundle, configuration: .init())
            for _ in 0..<20 where found == nil {
                try await Task.sleep(for: .milliseconds(150))
                found = AppScene.current(of: app, area: area)
            }
        }
        guard let scene = found else {
            if area != nil { throw CutError.recordingAreaUnavailable }
            throw CutError.message("Open a window in \(app.localizedName ?? "the app"), then try again.")
        }

        let content = try await Self.content()
        guard let filter = Self.filter(for: scene, in: content) else {
            if area != nil { throw CutError.recordingAreaUnavailable }
            throw CutError.message("The window closed before the recording started. Try again.")
        }
        let view = Self.pictureConfiguration(area: scene.area, scale: Double(filter.pointPixelScale), grows: area == nil)
        let writer = try MovieWriter(url: url, width: view.width, height: view.height,
                                     systemAudio: systemAudio, microphone: microphone)
        writer.onStart = { [onEvent] in onEvent(.started) }
        writer.onFailure = { [onEvent] in onEvent(.failed($0)) }
        queue.sync { self.writer = writer }

        if microphone || systemAudio {
            guard let display = content.displays.first else { throw CutError.message("No display is available.") }
            let configuration = Self.soundConfiguration(microphone: microphone, systemAudio: systemAudio)
            let sound = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                                 configuration: configuration, delegate: self)
            if systemAudio { try sound.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
            if microphone { try sound.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
            self.sound = sound
            try await sound.startCapture()
        }
        let picture = SCStream(filter: filter, configuration: view, delegate: self)
        try picture.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        self.picture = picture
        try await picture.startCapture()
        follow(app, area: area, from: scene, view: view)
        if microphone { followMicrophone(systemAudio: systemAudio) }
    }

    /// Follows windows that open, close, move or resize, such as a call window. A single
    /// moving window needs no update here because macOS captures the window itself.
    @MainActor
    private func follow(_ app: NSRunningApplication, area: AppArea?, from first: AppScene, view: SCStreamConfiguration) {
        var current = first
        tasks.append(Task { @MainActor [weak self] in
            var delay = 250
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let self, let picture, !Task.isCancelled else { return }
                // Keep the last picture when no window is visible, for example on another Space.
                guard let next = AppScene.current(of: app, area: area), next != current else {
                    delay = 250
                    continue
                }
                delay = 33
                do {
                    if next.source != current.source {
                        guard let filter = Self.filter(for: next, in: try await Self.content()) else { continue }
                        try await picture.updateContentFilter(filter)
                    }
                    view.sourceRect = next.area
                    try await picture.updateConfiguration(view)
                    current = next
                } catch { delay = 250 }
            }
        })
    }

    /// Moves to the new default microphone when headphones connect or disconnect.
    @MainActor
    private func followMicrophone(systemAudio: Bool) {
        var device = AVCaptureDevice.default(for: .audio)?.uniqueID
        tasks.append(Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let sound, !Task.isCancelled else { return }
                guard let input = AVCaptureDevice.default(for: .audio)?.uniqueID, input != device else { continue }
                let configuration = Self.soundConfiguration(microphone: true, systemAudio: systemAudio)
                if (try? await sound.updateConfiguration(configuration)) != nil { device = input }
            }
        })
    }

    private static func content() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    }

    private static func filter(for scene: AppScene, in content: SCShareableContent) -> SCContentFilter? {
        switch scene.source {
        case .window(let id):
            return content.windows.first { $0.windowID == id }.map(SCContentFilter.init(desktopIndependentWindow:))
        case .display(let id, let processes):
            guard let display = content.displays.first(where: { $0.displayID == id }) else { return nil }
            let apps = content.applications.filter { processes.contains($0.processID) }
            return SCContentFilter(display: display, including: apps, exceptingWindows: [])
        }
    }

    nonisolated static func pictureConfiguration(area: CGRect, scale: Double, grows: Bool) -> SCStreamConfiguration {
        // A chat window can be small. Leave room for a call window that opens larger.
        let scale = max(scale, 1, grows ? 1280 / max(area.width, area.height) : 1)
        let configuration = ScreenRecorder.configuration(width: area.width * scale, height: area.height * scale,
                                                          microphone: false, systemAudio: false)
        configuration.sourceRect = area
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = true
        configuration.ignoreShadowsDisplay = true
        configuration.ignoreShadowsSingleWindow = true
        // The encoder's own format takes less than half the memory of BGRA.
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.queueDepth = 4
        return configuration
    }

    private nonisolated static func soundConfiguration(microphone: Bool, systemAudio: Bool) -> SCStreamConfiguration {
        let configuration = ScreenRecorder.configuration(width: 64, height: 36, microphone: microphone,
                                                          systemAudio: systemAudio)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.sampleRate = Int(MovieWriter.sampleRate)
        configuration.channelCount = 2
        configuration.excludesCurrentProcessAudio = true
        if microphone { configuration.microphoneCaptureDeviceID = AVCaptureDevice.default(for: .audio)?.uniqueID }
        return configuration
    }

    @MainActor
    func pause() throws {
        queue.sync { writer?.pause() }
        onEvent(.paused)
    }

    @MainActor
    func resume() throws {
        queue.sync { writer?.resume() }
        onEvent(.resumed)
    }

    @MainActor
    func stop() async throws {
        if let stopping { return try await stopping.value }
        let task = Task { @MainActor in
            for task in tasks { task.cancel() }
            let writer = queue.sync {
                self.writer?.end()
                return self.writer
            }
            // A stream that macOS already ended reports an error here. The file is still good.
            try? await picture?.stopCapture()
            try? await sound?.stopCapture()
            guard let writer else { return }
            try await writer.finish()
            completedFiles = [writer.url]
            onEvent(.finished)
        }
        stopping = task
        try await task.value
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen: writer?.appendPicture(sampleBuffer)
        case .audio: writer?.appendSystemAudio(sampleBuffer)
        case .microphone: writer?.appendMicrophone(sampleBuffer)
        @unknown default: break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard stopping == nil else { return }
            if (error as NSError).code == SCStreamError.Code.userStopped.rawValue {
                do { try await stop() } catch { onEvent(.failed(error.localizedDescription)) }
            } else {
                onEvent(.failed(error.localizedDescription))
            }
        }
    }
}

/// Writes samples that share the host clock into one MP4. Call it from a single queue.
final class MovieWriter: @unchecked Sendable {
    static let sampleRate = 48_000.0

    let url: URL
    var onStart: () -> Void = {}
    var onFailure: (String) -> Void = { _ in }

    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pixels: AVAssetWriterInputPixelBufferAdaptor
    private let system: AVAssetWriterInput?
    private let microphone: AVAssetWriterInput?
    private let voice = VoiceConverter()
    private var started = false
    private var ended = false
    private var failed = false
    private var pausedAt: CMTime?
    private var resumedAt = CMTime.zero
    private var skipped = CMTime.zero
    private var lastFrame: CVPixelBuffer?
    private var lastFrameTime = CMTime.zero
    private var sessionEnd = CMTime.zero
    private var audioEnds: [ObjectIdentifier: CMTime] = [:]

    init(url: URL, width: Int, height: Int, systemAudio: Bool, microphone: Bool) throws {
        self.url = url
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAllowFrameReorderingKey: false,
                AVVideoExpectedSourceFrameRateKey: RecordingPreferences.frameRate,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
            ],
        ])
        pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        func sound(channels: Int) -> AVAssetWriterInput {
            AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.sampleRate,
                AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: 96_000 * channels,
            ])
        }
        system = systemAudio ? sound(channels: 2) : nil
        self.microphone = microphone ? sound(channels: 1) : nil
        for input in [video, system, self.microphone].compactMap({ $0 }) {
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw CutError.message("Could not set up the app recording.") }
            writer.add(input)
        }
        guard writer.startWriting() else {
            throw writer.error ?? CutError.message("Could not create the recording file.")
        }
    }

    private static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    func pause(at time: CMTime = now) {
        guard pausedAt == nil else { return }
        pausedAt = time
    }

    func resume(at time: CMTime = now) {
        guard let pausedAt else { return }
        skipped = skipped + time - pausedAt
        resumedAt = time
        self.pausedAt = nil
    }

    /// Movie time of a sample, or nil when it falls outside the recorded portions.
    private func position(_ time: CMTime) -> CMTime? {
        guard !ended, !failed, time.isValid, time >= resumedAt, pausedAt.map({ time < $0 }) ?? true else { return nil }
        return time - skipped
    }

    func appendPicture(_ sample: CMSampleBuffer) {
        let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        if let status = info?.first?[.status] as? Int, status != SCFrameStatus.complete.rawValue { return }
        guard let image = sample.imageBuffer, let time = position(sample.presentationTimeStamp) else { return }
        if !started {
            writer.startSession(atSourceTime: time)
            started = true
            append(image, at: time)
            onStart()
        } else if time > lastFrameTime {
            append(image, at: time)
        }
    }

    private func append(_ image: CVPixelBuffer, at time: CMTime) {
        guard video.isReadyForMoreMediaData else { return }
        if pixels.append(image, withPresentationTime: time) {
            lastFrame = image
            lastFrameTime = time
        } else { fail() }
    }

    func appendSystemAudio(_ sample: CMSampleBuffer) {
        if let system { append(sample, to: system) }
    }

    func appendMicrophone(_ sample: CMSampleBuffer) {
        guard let microphone, started, let converted = voice.convert(sample) else { return }
        append(converted, to: microphone)
    }

    private func append(_ sample: CMSampleBuffer, to input: AVAssetWriterInput) {
        guard started, var time = position(sample.presentationTimeStamp), input.isReadyForMoreMediaData else { return }
        // Joins around a pause and small clock differences must not overlap.
        let key = ObjectIdentifier(input)
        if let end = audioEnds[key], time < end {
            guard (end - time).seconds < 0.01 else { return }
            time = end
        }
        guard let shifted = try? CMSampleBuffer(copying: sample, withNewTiming: [
            CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(Self.sampleRate)),
                               presentationTimeStamp: time, decodeTimeStamp: .invalid),
        ]) else { return }
        if input.append(shifted) {
            audioEnds[key] = time + CMTime(value: CMTimeValue(sample.numSamples), timescale: CMTimeScale(Self.sampleRate))
        } else { fail() }
    }

    private func fail() {
        guard !failed else { return }
        failed = true
        onFailure(writer.error?.localizedDescription ?? "Could not write the recording.")
    }

    /// Stops accepting samples. A window that stopped changing sends no new frames, so
    /// repeat the last one to keep the picture as long as the sound.
    func end(at time: CMTime = now) {
        guard !ended else { return }
        let end = (pausedAt ?? time) - skipped
        let time = end - CMTime(value: 1, timescale: 30)
        if started, !failed, let lastFrame, time > lastFrameTime { append(lastFrame, at: time) }
        sessionEnd = max(end, lastFrameTime)
        ended = true
        lastFrame = nil
    }

    func finish() async throws {
        guard started else {
            writer.cancelWriting()
            throw CutError.message("The app did not show a picture to record.")
        }
        // Without this, the last picture lasts as long as the still picture before it.
        writer.endSession(atSourceTime: sessionEnd)
        for input in [video, system, microphone].compactMap({ $0 }) { input.markAsFinished() }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? CutError.message("Could not save the recording.")
        }
    }
}

/// Headphones and the built-in microphone use different formats, and a file track allows
/// one. This turns every input into 48 kHz mono, also when the device changes mid-call.
private final class VoiceConverter {
    private let output = AVAudioFormat(standardFormatWithSampleRate: MovieWriter.sampleRate, channels: 1)!
    private var converter: AVAudioConverter?

    func convert(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let description = sample.formatDescription, sample.numSamples > 0 else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        if converter?.inputFormat != format {
            converter = AVAudioConverter(from: format, to: output)
            converter?.channelMap = [0]
        }
        let frames = AVAudioFrameCount(sample.numSamples)
        let capacity = AVAudioFrameCount(Double(frames) * output.sampleRate / format.sampleRate) + 64
        guard let converter, let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return nil }
        input.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames),
                                                           into: input.mutableAudioBufferList) == noErr else { return nil }
        var consumed = false
        let status = converter.convert(to: result, error: nil) { _, state in
            state.pointee = consumed ? .noDataNow : .haveData
            defer { consumed = true }
            return consumed ? nil : input
        }
        guard status != .error, result.frameLength > 0 else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(output.sampleRate)),
                                        presentationTimeStamp: sample.presentationTimeStamp, decodeTimeStamp: .invalid)
        var converted: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
                                   refcon: nil, formatDescription: output.formatDescription,
                                   sampleCount: CMItemCount(result.frameLength), sampleTimingEntryCount: 1,
                                   sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil,
                                   sampleBufferOut: &converted) == noErr, let converted,
              CMSampleBufferSetDataBufferFromAudioBufferList(converted, blockBufferAllocator: nil,
                                                             blockBufferMemoryAllocator: nil, flags: 0,
                                                             bufferList: result.audioBufferList) == noErr else { return nil }
        return converted
    }
}
