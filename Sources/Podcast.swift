import Accelerate
import AVFoundation
import CoreGraphics
import CoreImage
import ImageIO
import Vision

/// How strong each pitch band of a recording is in every video frame.
struct PodcastWave: Sendable {
    static let bands = 40
    static let frameRate = 30
    let duration: Double
    private let levels: [Float]
    var frames: Int { levels.count / Self.bands }

    static func frame(at time: Double) -> Int { Int(time * Double(frameRate) + 0.01) }

    /// Values from 0 to 1, from the lowest pitch to the highest.
    func bars(at frame: Int) -> ArraySlice<Float> {
        let first = min(max(0, frame), frames - 1) * Self.bands
        return levels[first..<first + Self.bands]
    }

    /// Reads the sound in small pieces, so a long recording needs little memory.
    init(audio file: URL) async throws {
        let rate = 16_000, window = 1024, half = window / 2
        let asset = AVURLAsset(url: file)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw CutError.message("This file has no audio track.")
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CutError.message("Cut could not read this audio.") }

        let spectrum = Spectrum(size: window, rate: rate)
        // Silence before the start lets the first window be centered on the first frame.
        var samples = [Float](repeating: 0, count: half), dropped = -half, total = 0
        var decibels: [Float] = []
        func measure(until end: Int) {
            while true {
                // The middle of the time that the frame is on screen.
                let center = (2 * (decibels.count / Self.bands) + 1) * rate / (2 * Self.frameRate)
                guard center < total, center + half <= end else { return }
                let first = center - half - dropped
                decibels += spectrum.bands(samples[first..<first + window])
                if first > rate {
                    samples.removeFirst(first)
                    dropped += first
                }
            }
        }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            var piece = [Float](repeating: 0, count: count)
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                             destination: &piece) == noErr else {
                throw CutError.message("Cut could not read this audio.")
            }
            samples += piece
            total += count
            measure(until: total)
        }
        if reader.status == .failed { throw reader.error ?? CutError.message("Cut could not read this audio.") }
        samples += [Float](repeating: 0, count: window)
        measure(until: total + window)
        guard !decibels.isEmpty else { throw CutError.message("This recording is too short.") }
        duration = Double(total) / Double(rate)
        levels = Self.scale(decibels)
    }

    /// Fits each band to its own loud moments, then lets the bars fall slower than they rise.
    private static func scale(_ decibels: [Float]) -> [Float] {
        let frames = decibels.count / bands
        let tops = (0..<bands).map { band in
            let values = stride(from: band, to: decibels.count, by: bands * max(1, frames / 4000)).map { decibels[$0] }.sorted()
            return values[Int(Float(values.count - 1) * 0.97)]
        }
        let loudest = max(tops.max() ?? 0, -50)
        var levels = [Float](repeating: 0, count: decibels.count)
        for band in 0..<bands {
            let top = max(tops[band], loudest - 28)
            var current: Float = 0
            for frame in 0..<frames {
                let value = min(1, max(0, (decibels[frame * bands + band] - top + 30) / 30))
                current = max(value * value, current * 0.72)
                levels[frame * bands + band] = current
            }
        }
        return levels
    }

    private final class Spectrum {
        private let size: Int
        private let transform: vDSP.FFT<DSPSplitComplex>
        private let shape: [Float]
        private let edges: [Int]

        init(size: Int, rate: Int) {
            self.size = size
            transform = vDSP.FFT(log2n: vDSP_Length(log2(Double(size))), radix: .radix2, ofType: DSPSplitComplex.self)!
            shape = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
            // Equal musical steps between 90 Hz and 6.5 kHz, at least one spectrum line each.
            var edges = [Int(90 * Double(size) / Double(rate))]
            for band in 1...PodcastWave.bands {
                let pitch = 90 * pow(6500 / 90, Double(band) / Double(PodcastWave.bands))
                edges.append(max(edges[band - 1] + 1, Int(pitch * Double(size) / Double(rate))))
            }
            self.edges = edges
        }

        func bands(_ samples: ArraySlice<Float>) -> [Float] {
            let shaped = vDSP.multiply(samples, shape)
            var real = [Float](repeating: 0, count: size / 2), imaginary = real, power = real
            real.withUnsafeMutableBufferPointer { real in
                imaginary.withUnsafeMutableBufferPointer { imaginary in
                    var split = DSPSplitComplex(realp: real.baseAddress!, imagp: imaginary.baseAddress!)
                    shaped.withUnsafeBytes {
                        vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(size / 2))
                    }
                    transform.forward(input: split, output: &split)
                    vDSP.squareMagnitudes(split, result: &power)
                }
            }
            let scale = 1 / Float(size * size)
            return zip(edges, edges.dropFirst()).map { first, end in
                10 * log10(vDSP.mean(power[first..<min(end, size / 2)]) * scale + 1e-12)
            }
        }
    }
}

/// The parts of a podcast project that do not change while editing.
struct PodcastScene: @unchecked Sendable {
    let voice: String
    let avatar: CGImage?
    let avatarMedia: ProjectMedia?
    let wave: PodcastWave

    /// The avatar and its bars at a few moments, for the timeline.
    func thumbnails() -> [TimelineThumbnail] {
        guard let art = try? PodcastArt(size: CGSize(width: 320, height: 320), avatar: avatar, background: nil) else { return [] }
        let count = Int(min(48, max(1, ceil(wave.duration / 2.5))))
        return (0..<count).compactMap { index in
            let time = wave.duration * (Double(index) + 0.5) / Double(count)
            return art.badge(bars: wave.bars(at: PodcastWave.frame(at: time))).map { TimelineThumbnail(time: time, image: $0) }
        }
    }
}

extension PodcastScene {
    func templatePictures() -> [PodcastTemplate: CGImage] {
        let loud = wave.bars(at: PodcastWave.frame(at: min(5, wave.duration / 2)))
        return Dictionary(uniqueKeysWithValues: PodcastTemplate.allCases.compactMap { template in
            let layout = PodcastLayout(template: template, episode: "Episode 1", title: "Your title")
            let art = try? PodcastArt(size: CGSize(width: 288, height: 162), avatar: avatar, background: nil, layout: layout)
            return art?.image(bars: loud).map { (template, $0) }
        })
    }
}

/// The pictures that people see before they play an episode.
struct PodcastCovers: Sendable {
    let youtube: URL
    let spotify: URL

    /// Saves both as JPEG with the look of the video, but without the sound bars. An existing file is never replaced.
    static func save(_ scene: PodcastScene, picture: CGImage?, layout: PodcastLayout, name: String, in folder: URL,
                     onSave: (URL) -> Void = { _ in }) throws -> Self {
        func save(_ side: CGSize, _ service: String) throws -> URL {
            let art = try PodcastArt(size: side, avatar: scene.avatar, background: picture, layout: layout, isCover: true)
            var file = folder.appendingPathComponent("\(name) - \(service).jpg"), number = 2
            while FileManager.default.fileExists(atPath: file.path) {
                file = folder.appendingPathComponent("\(name) - \(service) (\(number)).jpg")
                number += 1
            }
            let data = NSMutableData()
            guard let output = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
                throw CutError.message("Cut could not draw the cover.")
            }
            CGImageDestinationAddImage(output, art.base, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
            guard CGImageDestinationFinalize(output) else { throw CutError.message("Cut could not save the cover.") }
            try (data as Data).write(to: file, options: .withoutOverwriting)
            onSave(file)
            return file
        }
        return Self(youtube: try save(CGSize(width: 1280, height: 720), "YouTube"),
                    spotify: try save(CGSize(width: 3000, height: 3000), "Spotify"))
    }
}

struct PodcastPicture: @unchecked Sendable {
    let title: String
    let image: CGImage
    let media: ProjectMedia?
}

/// Draws the podcast picture. The preview and the video use the same code.
struct PodcastArt: @unchecked Sendable {
    let size: CGSize
    /// Everything that does not move.
    let base: CGImage
    private let still: CIImage
    private let center: CGPoint
    private let radius: CGFloat
    /// The square that holds the avatar and its longest bars.
    private let area: CGRect
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let format = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    static var templateFolder = Bundle.main.resourceURL?.appendingPathComponent("Podcast", isDirectory: true)
    private static let templatePhotos: NSCache<NSURL, CGImage> = {
        let cache = NSCache<NSURL, CGImage>()
        cache.countLimit = 12
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()

    /// The middle and the bottom of captions.
    let captionArea: CGRect

    /// A cover has no bars, so its avatar takes some of their room.
    init(size: CGSize, avatar: CGImage?, background: CGImage?, layout: PodcastLayout = PodcastLayout(),
         isCover: Bool = false, sentence: SentenceLayout? = nil) throws {
        self.size = size
        let sentence = isCover ? nil : sentence
        radius = layout.radius(in: size, sentence: sentence) * (isCover ? 1.2 : 1)
        captionArea = sentence?.band ?? layout.captionArea(in: size)
        let spot = layout.avatarArea(in: size, sentence: sentence)
        area = CGRect(x: spot.minX, y: size.height - spot.maxY, width: spot.width, height: spot.height)
        center = CGPoint(x: area.midX, y: area.midY)
        guard let canvas = Self.canvas(size) else { throw CutError.message("Cut could not draw the podcast picture.") }
        let bounds = CGRect(origin: .zero, size: size)
        canvas.setFillColor(CGColor(gray: 0.055, alpha: 1))
        canvas.fill(bounds)
        canvas.interpolationQuality = .high
        if let background {
            canvas.draw(background, in: Self.filling(bounds, with: background))
            // A soft shade keeps the bars readable on a bright picture.
            let shade = CGGradient(colorSpace: Self.space, colorComponents: [0, 0, 0, 0.62, 0, 0, 0, 0.5, 0, 0, 0, 0],
                                   locations: [0, 0.55, 1], count: 3)!
            canvas.drawRadialGradient(shade, startCenter: center, startRadius: 0, endCenter: center,
                                      endRadius: radius * 2.36, options: [])
        } else if let name = layout.template.photoName,
                  let file = Self.templateFile(name, wide: size.width >= size.height), let photo = Self.templatePhoto(file) {
            canvas.draw(photo, in: Self.filling(bounds, with: photo, keepBottom: true))
        }
        if let sentence {
            // The running words stay readable on a bright part of the picture. In a tall one they are above it.
            let dark = size.height >= size.width * 1.5 ? 0.2 : 0.62
            let shade = CGGradient(colorSpace: Self.space, colorComponents: [0, 0, 0, dark, 0, 0, 0, dark, 0, 0, 0, 0], locations: [0, 0.6, 1], count: 3)!
            canvas.drawLinearGradient(shade, start: .zero, end: CGPoint(x: 0, y: sentence.band.maxY * 1.12), options: [])
        }
        layout.drawText(in: canvas, size: size, picture: background, sentence: sentence)
        let circle = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        canvas.saveGState()
        canvas.addEllipse(in: circle)
        canvas.clip()
        canvas.setFillColor(CGColor(gray: 0.16, alpha: 1))
        canvas.fill(circle)
        if let avatar { canvas.draw(avatar, in: Self.filling(circle, with: avatar)) }
        canvas.restoreGState()
        guard let image = canvas.makeImage() else { throw CutError.message("Cut could not draw the podcast picture.") }
        base = image
        still = CIImage(cgImage: base)
    }

    func image(bars: ArraySlice<Float>) -> CGImage? {
        guard let canvas = Self.canvas(size) else { return nil }
        canvas.draw(base, in: CGRect(origin: .zero, size: size))
        draw(bars, in: canvas)
        return canvas.makeImage()
    }

    /// Only the avatar and its bars.
    func badge(bars: ArraySlice<Float>) -> CGImage? {
        image(bars: bars)?.cropping(to: CGRect(x: area.minX, y: size.height - area.maxY, width: area.width, height: area.height))
    }

    /// One video frame. Only the small square with the bars is drawn again.
    func frame(bars: ArraySlice<Float>) -> CIImage? {
        guard !bars.isEmpty else { return still }
        guard let canvas = Self.canvas(area.size) else { return nil }
        canvas.translateBy(x: -area.minX, y: -area.minY)
        draw(bars, in: canvas)
        return canvas.makeImage().map {
            CIImage(cgImage: $0).transformed(by: CGAffineTransform(translationX: area.minX, y: area.minY)).composited(over: still)
        }
    }

    /// Low pitches are at the bottom and rise on both sides to the high ones at the top.
    private func draw(_ bars: ArraySlice<Float>, in canvas: CGContext) {
        guard !bars.isEmpty else { return }
        let step = CGFloat.pi / CGFloat(bars.count)
        let inner = radius * 1.12
        for (index, level) in bars.enumerated() {
            let outer = inner + radius * (0.015 + 0.46 * CGFloat(level))
            for side in [-1.0, 1.0] {
                let angle = -CGFloat.pi / 2 + side * (CGFloat(index) + 0.5) * step
                canvas.move(to: CGPoint(x: center.x + cos(angle) * inner, y: center.y + sin(angle) * inner))
                canvas.addLine(to: CGPoint(x: center.x + cos(angle) * outer, y: center.y + sin(angle) * outer))
            }
        }
        canvas.setLineCap(.round)
        canvas.setLineWidth(inner * step * 0.5)
        canvas.setStrokeColor(CGColor(gray: 1, alpha: 0.94))
        canvas.strokePath()
    }

    private static func canvas(_ size: CGSize) -> CGContext? {
        CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                  space: space, bitmapInfo: format)
    }

    private static func filling(_ area: CGRect, with image: CGImage, keepBottom: Bool = false) -> CGRect {
        let scale = max(area.width / CGFloat(image.width), area.height / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        return CGRect(x: area.midX - size.width / 2, y: keepBottom ? area.minY : area.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    private static func templateFile(_ name: String, wide: Bool) -> URL? {
        let shape = wide ? "wide" : "tall"
        return templateFolder?.appendingPathComponent("\(name)-\(shape).jpg")
    }

    private static func templatePhoto(_ file: URL) -> CGImage? {
        let key = file as NSURL
        if let photo = templatePhotos.object(forKey: key) { return photo }
        guard let photo = load(file) else { return nil }
        templatePhotos.setObject(photo, forKey: key, cost: photo.bytesPerRow * photo.height)
        return photo
    }

    static func load(_ file: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2400,
        ] as CFDictionary)
    }

    static func loadAvatar(_ file: URL) -> CGImage? { load(file).map(portrait) }

    /// A square around the largest face, or the middle of the picture when there is none.
    static func portrait(_ image: CGImage) -> CGImage {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        var side = min(width, height)
        var middle = CGPoint(x: width / 2, y: height / 2)
        let request = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: image).perform([request])
        if let face = request.results?.map(\.boundingBox).max(by: { $0.width * $0.height < $1.width * $1.height }) {
            side = min(side, face.height * height * 2.4)
            // Vision counts from the bottom.
            middle = CGPoint(x: face.midX * width, y: (1 - face.midY) * height)
        }
        let square = CGRect(x: min(max(0, middle.x - side / 2), width - side), y: min(max(0, middle.y - side / 2), height - side),
                            width: side, height: side)
        return image.cropping(to: square.integral) ?? image
    }
}

/// What the Podcast window hands to the editor.
struct PodcastDraft {
    let voice: String
    let video: URL
    let avatar: URL?
    let picture: URL?

    /// The video is alone in a new temporary folder, named after the recording.
    static func makeVideo(audio: URL, size: OutputSize, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let folder = URL.temporaryDirectory.appendingPathComponent("Cut-podcast-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent(audio.deletingPathExtension().lastPathComponent + ".mp4")
        do {
            try await PodcastVideo.write(audio: audio, size: size.dimensions, to: video, progress: progress)
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return video
    }
}

enum PodcastVideo {
    private static let frameRate = 10

    /// Writes a small dark MP4 with the voice, for the editor to draw the avatar and pictures on.
    /// A stopped or failed job leaves no file.
    static func write(audio file: URL, size shape: CGSize, to output: URL,
                      progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: file)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw CutError.message("This file has no audio track.")
        }
        let length = try await track.load(.timeRange).duration
        guard length.isNumeric, length.seconds >= 0.1 else { throw CutError.message("This recording is too short.") }
        let size = CGSize(width: shape.width / 5, height: shape.height / 5)
        let reader = try AVAssetReader(asset: asset)
        let sound = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(sound)

        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let picture = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(size.width * size.height),
                AVVideoMaxKeyFrameIntervalKey: 60, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ])
        let speech = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000,
        ])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: picture, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        writer.add(picture)
        writer.add(speech)
        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? CutError.message("Cut could not start the video.")
        }
        writer.startSession(atSourceTime: .zero)
        let job = Job(writer: writer, reader: reader, picture: picture, speech: speech, sound: sound, frames: frames)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await job.writePicture(length: length, progress: progress) }
                group.addTask { try await job.writeSpeech() }
                try await group.waitForAll()
            }
            writer.endSession(atSourceTime: length)
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? CutError.message("Cut could not finish the video.") }
        } catch {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    /// Each input is used by one task only.
    private struct Job: @unchecked Sendable {
        let writer: AVAssetWriter
        let reader: AVAssetReader
        let picture: AVAssetWriterInput
        let speech: AVAssetWriterInput
        let sound: AVAssetReaderTrackOutput
        let frames: AVAssetWriterInputPixelBufferAdaptor

        private func wait(for input: AVAssetWriterInput) async throws {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? CutError.message("Cut could not write the video.") }
                try await Task.sleep(for: .milliseconds(2))
            }
            try Task.checkCancellation()
        }

        func writePicture(length: CMTime, progress: @Sendable (Double) -> Void) async throws {
            var buffer: CVPixelBuffer?
            if let pool = frames.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
            guard let buffer else { throw CutError.message("Could not render a video frame.") }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), 0, CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let count = Int((length.seconds * Double(PodcastVideo.frameRate)).rounded(.up))
            for frame in 0..<count {
                try await wait(for: picture)
                guard frames.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: Int32(PodcastVideo.frameRate)))
                else { throw writer.error ?? CutError.message("Cut could not write the video.") }
                if frame % 15 == 0 { progress(Double(frame) / Double(count)) }
            }
            picture.markAsFinished()
        }

        func writeSpeech() async throws {
            while let sample = sound.copyNextSampleBuffer() {
                try await wait(for: speech)
                guard speech.append(sample) else { throw writer.error ?? CutError.message("Cut could not write the sound.") }
            }
            if reader.status == .failed { throw reader.error ?? CutError.message("Cut could not read this audio.") }
            speech.markAsFinished()
        }
    }
}
