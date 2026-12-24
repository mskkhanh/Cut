import AppKit
import AVFoundation
import ScreenCaptureKit

enum RecordingEvent: Sendable {
    case started
    case paused
    case resumed
    case finished
    case failed(String)
}

@MainActor
protocol MovieRecorder: AnyObject {
    var completedFiles: [URL] { get }
    func pause() throws
    func resume() throws
    func stop() async throws
}

final class ScreenRecorder: NSObject, SCRecordingOutputDelegate, SCStreamDelegate, MovieRecorder, @unchecked Sendable {
    private let onEvent: @Sendable (RecordingEvent) -> Void
    private var stream: SCStream?
    private var output: SCRecordingOutput?
    private var outputURL: URL?
    private var pausing = false
    private var started = false
    private var finished = false
    @MainActor private(set) var completedFiles: [URL] = []

    init(onEvent: @escaping @Sendable (RecordingEvent) -> Void) {
        self.onEvent = onEvent
    }

    @MainActor
    func start(display: SCDisplay, excluding: [SCWindow], microphone: Bool, systemAudio: Bool, url: URL) async throws {
        let filter = SCContentFilter(display: display, excludingWindows: excluding)
        let scale = max(1, Double(filter.pointPixelScale))
        let configuration = Self.configuration(
            width: filter.contentRect.width > 0 ? Double(filter.contentRect.width) * scale : Double(display.width),
            height: filter.contentRect.height > 0 ? Double(filter.contentRect.height) * scale : Double(display.height),
            microphone: microphone, systemAudio: systemAudio
        )
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        self.stream = stream
        try addOutput(to: stream, at: url)
        try await stream.startCapture()
    }

    @MainActor
    private func addOutput(to stream: SCStream, at url: URL) throws {
        let file = SCRecordingOutputConfiguration()
        file.outputURL = url
        file.outputFileType = .mp4
        file.videoCodecType = .h264
        let output = SCRecordingOutput(configuration: file, delegate: self)
        try stream.addRecordingOutput(output)
        self.output = output
        outputURL = url
    }

    @MainActor
    func pause() throws {
        guard let stream, let output else { throw CutError.message("There is no active screen recording.") }
        try stream.removeRecordingOutput(output)
        pausing = true
    }

    @MainActor
    func resume() throws {
        guard let stream, output == nil, let first = completedFiles.first else {
            throw CutError.message("There is no paused screen recording.")
        }
        let url = first.deletingPathExtension().appendingPathExtension("Part-\(UUID().uuidString).mp4")
        try addOutput(to: stream, at: url)
    }

    nonisolated static func configuration(width: Double, height: Double, microphone: Bool, systemAudio: Bool) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        let limit = Double(RecordingPreferences.sizeLimit)
        let scale = min(1, limit / max(1, width), limit / max(1, height),
                        sqrt((3840 * 2160) / max(1, width * height)))
        configuration.width = max(2, Int(width * scale) / 2 * 2)
        configuration.height = max(2, Int(height * scale) / 2 * 2)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(RecordingPreferences.frameRate))
        configuration.showsCursor = RecordingPreferences.showsPointer
        configuration.capturesAudio = systemAudio
        configuration.captureMicrophone = microphone
        return configuration
    }

    @MainActor
    func stop() async throws {
        guard let stream else { return }
        try await stream.stopCapture()
        if output == nil { complete() }
    }

    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in
            guard output === recordingOutput, !finished else { return }
            onEvent(started ? .resumed : .started)
            started = true
        }
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in
            guard output === recordingOutput, !finished else { return }
            if let outputURL { completedFiles.append(outputURL) }
            output = nil
            outputURL = nil
            if pausing {
                pausing = false
                onEvent(.paused)
            } else {
                complete()
            }
        }
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in
            guard output === recordingOutput, !finished else { return }
            onEvent(.failed(error.localizedDescription))
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // macOS can also end a recording from its own status menu. Let the
        // recording delegate finish writing the file for a normal user stop.
        Task { @MainActor in
            guard !finished else { return }
            if (error as NSError).code == SCStreamError.Code.userStopped.rawValue {
                pausing = false
                if output == nil { complete() }
            } else {
                onEvent(.failed(error.localizedDescription))
            }
        }
    }

    @MainActor
    private func complete() {
        guard !finished else { return }
        finished = true
        onEvent(.finished)
    }
}

final class CameraRecorder: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    let preview = AVCaptureVideoPreviewLayer()
    private let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "Cut.CameraRecording")
    private let onEvent: @Sendable (RecordingEvent) -> Void
    private var stopRequested = false

    init(onEvent: @escaping @Sendable (RecordingEvent) -> Void) {
        self.onEvent = onEvent
        super.init()
        preview.videoGravity = .resizeAspectFill
    }

    func start(microphone: Bool, url: URL) {
        queue.async { [self] in
            do {
                try configure(microphone: microphone, recordsMovie: true)
                session.startRunning()
                guard session.isRunning, output.connection(with: .video)?.isEnabled == true else {
                    throw CutError.message("The webcam could not start. Close any app using the camera and try again.")
                }
                output.startRecording(to: url, recordingDelegate: self)
            } catch {
                finish(.failed(error.localizedDescription))
            }
        }
    }

    func startPreview() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    try configure(microphone: false, recordsMovie: false)
                    session.startRunning()
                    guard session.isRunning, preview.connection?.isEnabled == true else {
                        throw CutError.message("The webcam preview could not start.")
                    }
                    continuation.resume()
                } catch {
                    if session.isRunning { session.stopRunning() }
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stopPreview() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    private func configure(microphone: Bool, recordsMovie: Bool) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        let preset: AVCaptureSession.Preset = recordsMovie ? .hd1920x1080 : .vga640x480
        if session.canSetSessionPreset(preset) { session.sessionPreset = preset }
        guard let camera = AVCaptureDevice.default(for: .video) else {
            throw CutError.message("No webcam is available.")
        }
        try add(camera)
        if microphone {
            guard let mic = AVCaptureDevice.default(for: .audio) else {
                throw CutError.message("No microphone is available.")
            }
            try add(mic)
        }
        if recordsMovie {
            guard session.canAddOutput(output) else { throw CutError.message("Could not set up webcam recording.") }
            session.addOutput(output)
        }
        // Attaching a preview changes the session's connections. Do it in this
        // initial configuration so showing the layer can't restart a live movie.
        preview.session = session
    }

    private func add(_ device: AVCaptureDevice) throws {
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw CutError.message("Could not use \(device.localizedName) for recording.")
        }
        session.addInput(input)
    }

    func stop() {
        queue.async { [self] in
            stopRequested = true
            if output.isRecording { output.stopRecording() }
        }
    }

    func pause() {
        queue.async { [self] in
            if output.isRecording && !output.isRecordingPaused { output.pauseRecording() }
        }
    }

    func resume() {
        queue.async { [self] in
            if output.isRecording && output.isRecordingPaused { output.resumeRecording() }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        onEvent(.started)
    }

    func fileOutput(_ output: AVCaptureFileOutput, didPauseRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        onEvent(.paused)
    }

    func fileOutput(_ output: AVCaptureFileOutput, didResumeRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        onEvent(.resumed)
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        queue.async { [self] in
            if let error, (error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool != true {
                finish(.failed(error.localizedDescription))
            } else if !stopRequested {
                finish(.failed("The webcam recording stopped unexpectedly."))
            } else {
                finish(.finished)
            }
        }
    }

    // The capture queue owns session state and the Stop request.
    private func finish(_ event: RecordingEvent) {
        if session.isRunning { session.stopRunning() }
        onEvent(event)
    }
}
