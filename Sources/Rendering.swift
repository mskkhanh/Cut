import AppKit
import AVFoundation
import CoreImage
import CoreText
import Darwin

struct VideoExportJob: Sendable {
    let size: OutputSize
    let url: URL
    let tags: [String]

    static func plan(sizes: [OutputSize], name: String, folder: URL, tags: [String] = [],
                     sourceSize: CGSize? = nil) -> [Self] {
        return sizes.map { size in
            let dimensions = size.dimensions(for: sourceSize)
            let dimensionSuffix = "\(Int(dimensions.width))x\(Int(dimensions.height))"
                + (size == .original && sizes.contains(where: { $0 != .original && $0.dimensions == dimensions })
                   ? "-Original" : "")
            let stem = sizes.count == 1 ? name : "\(name)-\(dimensionSuffix)"
            var destination = folder.appendingPathComponent(stem).appendingPathExtension("mp4")
            var suffix = 2
            while FileManager.default.fileExists(atPath: destination.path) {
                destination = folder.appendingPathComponent("\(stem) (\(suffix))").appendingPathExtension("mp4")
                suffix += 1
            }
            return Self(size: size, url: destination, tags: tags)
        }
    }

    func saveFinderTags() throws {
        guard !tags.isEmpty else { return }
        try (url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
    }
}

enum VideoFilter: String, Codable, CaseIterable, Identifiable, Sendable {
    case original, monochrome, vintage, western, sunset

    var id: Self { self }

    var label: String {
        switch self {
        case .original: "Original"
        case .monochrome: "Black and White"
        case .vintage: "Vintage Film"
        case .western: "Western"
        case .sunset: "Sunset"
        }
    }

    func apply(to image: CIImage) -> CIImage {
        switch self {
        case .original:
            return image
        case .monochrome:
            return image.applyingFilter("CIPhotoEffectMono")
        case .vintage:
            return image.applyingFilter("CISepiaTone", parameters: [kCIInputIntensityKey: 0.80])
                .applyingFilter("CIColorControls", parameters: [
                    kCIInputSaturationKey: 0.82, kCIInputContrastKey: 0.85, kCIInputBrightnessKey: 0.025
                ])
                .applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.40, kCIInputRadiusKey: 1.65])
        case .western:
            return image.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 0.60, kCIInputContrastKey: 1.24, kCIInputBrightnessKey: -0.022
            ])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1.08, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0.98, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0.72, w: 0)
            ])
        case .sunset:
            return image.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1.10, kCIInputContrastKey: 1.04
            ])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1.13, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0.99, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0.76, w: 0),
                "inputBiasVector": CIVector(x: 0.035, y: 0.014, z: 0.018, w: 0)
            ])
        }
    }
}

struct VideoEdit {
    let asset: AVComposition
    let video: AVVideoComposition
    let audioMix: AVAudioMix?

    init(source: SourceVideo, timeline: CutTimeline, captions: [Caption], size: OutputSize, framing: Framing,
         music: [MusicClip] = [], captionStyle: SubtitleStyle = .outline, captionsApplied: Bool? = nil, filter: VideoFilter = .original,
         recordings: [UUID: SourceVideo] = [:],
         podcast: PodcastScene? = nil, picture: PodcastPicture? = nil,
         layout: PodcastLayout = PodcastLayout()) throws {
        let edit = AVMutableComposition()
        let renderSize = size.dimensions(for: source.originalOutputDimensions)
        let sentenceLayout = captionStyle == .sentence && (captionsApplied ?? !captions.isEmpty) ? SentenceLayout(size: renderSize) : nil
        let art = try podcast.map {
            try PodcastArt(size: renderSize, avatar: $0.avatar, background: picture?.image, layout: layout, sentence: sentenceLayout)
        }
        let clips = try (sentenceLayout == nil ? timeline.continuousClips : timeline.clips).map { clip in
            guard let id = clip.recordingID else { return (clip, source) }
            guard let recording = recordings[id] else { throw CutError.message("A recorded clip is unavailable.") }
            return (clip, recording)
        }
        let audio: AVMutableCompositionTrack?
        if clips.contains(where: { $0.1.audio != nil }) {
            guard let voice = edit.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw CutError.message("Could not create the video's audio track.")
            }
            audio = voice
        } else {
            audio = nil
        }
        let words = sentenceLayout == nil ? timeline.captionsAt30FPS(captions) : []
        let spoken = sentenceLayout == nil ? [:] : Dictionary(grouping: captions.sorted { $0.span.start < $1.span.start }, by: \.recordingID)
        var videoTracks: [UUID?: AVMutableCompositionTrack] = [:]
        var instructions: [VideoInstruction] = []
        var destination = CMTime.zero
        for (clip, media) in clips {
            let track: AVMutableCompositionTrack
            if let existing = videoTracks[clip.recordingID] {
                track = existing
            } else {
                guard let created = edit.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw CutError.message("Could not create a video track.")
                }
                videoTracks[clip.recordingID] = created
                track = created
            }
            let range = clip.source.timeRange
            Self.pad(track, to: destination)
            try track.insertTimeRange(range, of: media.video, at: destination)
            if let track = audio, let input = media.audio, let available = media.audioRange {
                let overlap = CMTimeRangeGetIntersection(range, otherRange: available)
                if overlap.duration > .zero {
                    let position = destination + (overlap.start - range.start)
                    Self.pad(track, to: position)
                    try track.insertTimeRange(overlap, of: input, at: position)
                }
            }
            instructions.append(VideoInstruction(
                range: CMTimeRange(start: destination, duration: range.duration),
                trackID: track.trackID, transform: media.transform, captions: words,
                framing: framing, captionStyle: captionStyle, filter: filter,
                sentenceLayout: sentenceLayout, sentences: sentenceLayout?.sentences(spoken[clip.recordingID] ?? [], in: clip) ?? [],
                podcast: clip.recordingID == nil ? art.flatMap { art in
                    podcast.map { .init(art: art, wave: $0.wave, start: clip.source.start) }
                } : nil
            ))
            destination = destination + range.duration
        }
        let musicRanges = music.compactMap { clip in clip.visible(in: destination.seconds).map { (clip, $0) } }
        if !musicRanges.isEmpty {
            guard let background = edit.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw CutError.message("Could not create a music track.")
            }
            for (clip, span) in musicRanges.sorted(by: { $0.1.start < $1.1.start }) {
                let position = span.timeRange.start
                Self.pad(background, to: position)
                let length = min(span.timeRange.duration, clip.music.range.duration)
                let range = CMTimeRange(start: clip.music.range.start, duration: length)
                try background.insertTimeRange(range, of: clip.music.track, at: position)
            }
            let mix = AVMutableAudioMix()
            mix.inputParameters = [Self.musicLevels(trackID: background.trackID, music: music, duration: destination.seconds)]
            if let audio {
                let voice = AVMutableAudioMixInputParameters(track: audio)
                voice.setVolume(1, at: .zero)
                mix.inputParameters.append(voice)
            }
            audioMix = mix
        } else {
            audioMix = nil
        }

        let result = AVMutableVideoComposition()
        result.renderSize = renderSize
        result.frameDuration = CMTime(value: 1, timescale: Self.frameRate(
            of: clips.map(\.1), keepsFilmRate: podcast == nil && words.isEmpty))
        result.customVideoCompositorClass = WordCompositor.self
        result.instructions = instructions
        asset = edit.copy() as! AVComposition
        video = result.copy() as! AVVideoComposition
    }

    /// Zoom records 25 frames per second. Making 30 of them repeats frames and takes longer to export.
    /// Word captions and podcast waves are timed for 30.
    private static func frameRate(of media: [SourceVideo], keepsFilmRate: Bool) -> CMTimeScale {
        guard keepsFilmRate, let first = media.first?.frameRate,
              let rate = [24, 25].first(where: { abs(first - $0) < 0.1 }),
              media.allSatisfy({ abs($0.frameRate - rate) < 0.1 }) else { return 30 }
        return CMTimeScale(rate)
    }

    private static func pad(_ track: AVMutableCompositionTrack, to position: CMTime) {
        let end = track.timeRange.end
        if position > end {
            track.insertEmptyTimeRange(CMTimeRange(start: end, end: position))
        }
    }

    static func musicLevels(trackID: CMPersistentTrackID, music: [MusicClip], duration: Double) -> AVAudioMixInputParameters {
        let levels = AVMutableAudioMixInputParameters()
        levels.trackID = trackID
        for clip in music.sorted(by: { $0.start < $1.start }) {
            guard let range = clip.visible(in: duration) else { continue }
            levels.setVolume(Float(clip.volume), at: range.timeRange.start)
        }
        return levels
    }

    func playerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        item.videoComposition = video
        item.audioMix = audioMix
        if let audioMix {
            let audible = Set(audioMix.inputParameters.map(\.trackID))
            for track in item.tracks {
                if let id = track.assetTrack?.trackID, audible.contains(id) { track.isEnabled = true }
            }
        }
        return item
    }

    func export(to output: URL, replaceExisting: Bool = true,
                progress: @escaping @Sendable (Double) async -> Void) async throws {
        // Without this, macOS slows Cut down while another app is in front.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Exporting video")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        // Stage in the destination directory so a completed file can replace the chosen
        // output atomically. A failed export leaves any previous file intact.
        // The writer leaves a work file next to its output, so it gets a folder of its own.
        let work = output.deletingLastPathComponent().appendingPathComponent(".cut-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        let staged = work.appendingPathComponent("video.mp4")
        let (fractions, report) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
        let monitor = Task { for await fraction in fractions { await progress(fraction) } }
        defer {
            report.finish()
            monitor.cancel()
        }
        try await VideoWriter(edit: self, output: staged).run { report.yield($0) }
        try Task.checkCancellation()
        let error = staged.withUnsafeFileSystemRepresentation { oldPath in
            output.withUnsafeFileSystemRepresentation { newPath -> Int32 in
                guard let oldPath, let newPath else { return EINVAL }
                let result = replaceExisting ? Darwin.rename(oldPath, newPath)
                    : Darwin.renamex_np(oldPath, newPath, UInt32(RENAME_EXCL))
                return result == 0 ? 0 : errno
            }
        }
        guard error == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
        }
    }
}

final class VideoInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let requiredSourceTrackIDs: [NSValue]?
    let trackID: CMPersistentTrackID
    let transform: CGAffineTransform
    let captions: [Caption]
    let framing: Framing
    let captionStyle: SubtitleStyle
    let filter: VideoFilter
    let sentenceLayout: SentenceLayout?
    let sentences: [CaptionSentence]
    let podcast: Podcast?

    struct Podcast {
        let art: PodcastArt
        let wave: PodcastWave
        /// Where the clip starts in the recording.
        let start: Double

        func frame(at clipTime: Double) -> CIImage? {
            art.frame(bars: wave.bars(at: PodcastWave.frame(at: start + clipTime)))
        }
    }

    init(range: CMTimeRange, trackID: CMPersistentTrackID, transform: CGAffineTransform,
         captions: [Caption], framing: Framing, captionStyle: SubtitleStyle, filter: VideoFilter,
         sentenceLayout: SentenceLayout? = nil, sentences: [CaptionSentence] = [],
         podcast: Podcast? = nil) {
        timeRange = range
        self.trackID = trackID
        self.transform = transform
        self.captions = captions
        self.framing = framing
        self.captionStyle = captionStyle
        self.filter = filter
        self.sentenceLayout = sentenceLayout
        self.sentences = sentences
        self.podcast = podcast
        requiredSourceTrackIDs = [NSNumber(value: trackID)]
    }

    func caption(at time: Double) -> Caption? {
        var low = 0
        var high = captions.count
        while low < high {
            let mid = (low + high) / 2
            if captions[mid].span.start <= time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low > 0, time < captions[low - 1].span.end else { return nil }
        return captions[low - 1]
    }
}

final class WordCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let labels = NSCache<NSString, CIImage>()
    private let sentencePictures = SentencePictureCache()
    private let finishing = DispatchQueue(label: "local.khanh.cut.frames", qos: .userInitiated)

    override init() {
        super.init()
        labels.countLimit = 300
        labels.totalCostLimit = 18_000_000
    }

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        let size = request.renderContext.size
        let bounds = CGRect(origin: .zero, size: size)
        guard let instruction = request.videoCompositionInstruction as? VideoInstruction,
              let picture = picture(for: instruction, in: request, size: size),
              let target = request.renderContext.newPixelBuffer() else {
            request.finish(with: CutError.message("Could not render a video frame."))
            return
        }
        let filtered = instruction.filter.apply(to: picture)
        var frame = filtered.composited(over: CIImage(color: .black).cropped(to: bounds)).cropped(to: bounds)
        let time = request.compositionTime.seconds
        let style = instruction.captionStyle
        let area = instruction.podcast?.art.captionArea
            ?? CGRect(x: 0, y: size.height * (size.height > size.width ? 0.22 : 0.18), width: size.width, height: 0)
        if let layout = instruction.sentenceLayout {
            if let sentence = CaptionSentence.active(in: instruction.sentences, at: time),
               let pictures = sentencePictures.picture(sentence, layout: layout, context: context, colorSpace: colorSpace) {
                frame = pictures.image(at: time, during: sentence.span).composited(over: frame)
            }
        } else if let word = instruction.caption(at: time),
           let overlay = label(word.text, width: size.width, availableWidth: area.width, style: style) {
            let motion = style.animation(elapsed: time - word.span.start, duration: word.span.duration, width: size.width)
            var layer = overlay.transformed(by: CGAffineTransform(scaleX: motion.scale, y: motion.scale))
            if motion.opacity < 1 {
                layer = layer.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: motion.opacity)
                ])
            }
            let centered = layer.transformed(by: CGAffineTransform(
                translationX: (area.midX - layer.extent.width / 2).rounded(),
                y: (area.minY + (overlay.extent.height - layer.extent.height) / 2 + motion.y).rounded()
            ))
            frame = centered.composited(over: frame)
        }
        let destination = CIRenderDestination(pixelBuffer: target)
        destination.colorSpace = colorSpace
        do {
            let task = try context.startTask(toRender: frame, from: bounds, to: destination, at: .zero)
            finishing.async {
                do {
                    try task.waitUntilCompleted()
                    request.finish(withComposedVideoFrame: target)
                } catch { request.finish(with: error) }
            }
        } catch { request.finish(with: error) }
    }

    private func picture(for instruction: VideoInstruction, in request: AVAsynchronousVideoCompositionRequest,
                         size: CGSize) -> CIImage? {
        if let podcast = instruction.podcast {
            return podcast.frame(at: (request.compositionTime - instruction.timeRange.start).seconds)
        }
        guard let source = request.sourceFrame(byTrackID: instruction.trackID) else { return nil }
        let input = CIImage(cvPixelBuffer: source)
        // AVFoundation's preferred transform uses top-left coordinates.
        let orientedRect = input.extent.applying(instruction.transform).standardized
        let flipInput = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: input.extent.height)
        let flipOutput = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -orientedRect.minX, ty: orientedRect.maxY)
        let transform = flipInput.concatenating(instruction.transform).concatenating(flipOutput)
        let oriented = input.transformed(by: transform)
        let xScale = size.width / oriented.extent.width
        let yScale = size.height / oriented.extent.height
        let scale = instruction.framing == .fill ? max(xScale, yScale) : min(xScale, yScale)
        let scaled = oriented.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return scaled.transformed(by: CGAffineTransform(translationX: (size.width - scaled.extent.width) / 2,
                                                        y: (size.height - scaled.extent.height) / 2))
    }

    private func label(_ text: String, width: CGFloat, availableWidth: CGFloat, style: SubtitleStyle) -> CIImage? {
        let key = "\(Int(width))|\(Int(availableWidth))|\(style.rawValue)|\(text)" as NSString
        if let cached = labels.object(forKey: key) { return cached }

        let textColor = style == .yellow ? CGColor(red: 1, green: 0.83, blue: 0.19, alpha: 1)
            : CGColor(gray: 1, alpha: 1)
        let outlineColor = CGColor(gray: 0, alpha: 1)
        func makeLine(size: CGFloat, stroke: Bool = false) -> CTLine {
            let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, size, nil)
            var attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColor
            ]
            if stroke {
                attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = outlineColor
                attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = style.strokePercent
            }
            return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        }

        var fontSize = width * 0.074
        let padding = availableWidth * 0.035
        let maxLabelWidth = availableWidth * (availableWidth < width && style == .pop ? 0.85 : 0.90)
        let maxTextWidth = maxLabelWidth - padding * 2
        let initialWidth = CTLineGetTypographicBounds(makeLine(size: fontSize), nil, nil, nil)
        if initialWidth > maxTextWidth { fontSize *= maxTextWidth / initialWidth }
        let line = makeLine(size: fontSize)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let textWidth = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        let imageWidth = Int(ceil(textWidth + padding * 2))
        let imageHeight = Int(ceil(ascent + descent + padding))
        guard let canvas = CGContext(data: nil, width: imageWidth, height: imageHeight, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: colorSpace,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let position = CGPoint(x: padding, y: padding / 2 + descent)
        canvas.setLineJoin(.round)
        if style == .shadow {
            canvas.saveGState()
            canvas.setShadow(offset: CGSize(width: 0, height: -fontSize * 0.08),
                             blur: fontSize * 0.16, color: CGColor(gray: 0, alpha: 0.9))
        }
        canvas.textPosition = position
        CTLineDraw(makeLine(size: fontSize, stroke: true), canvas)
        if style == .shadow { canvas.restoreGState() }
        canvas.textPosition = position
        CTLineDraw(line, canvas)
        guard let image = canvas.makeImage() else { return nil }
        let overlay = CIImage(cgImage: image)
        labels.setObject(overlay, forKey: key, cost: imageWidth * imageHeight * 4)
        return overlay
    }
}
