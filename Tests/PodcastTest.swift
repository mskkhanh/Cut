import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

/// Measures the bars in the finished MP4 against the sound in the same MP4.
enum PodcastTest {
    static func run(scratch: URL) async throws {
        let audio = scratch.appendingPathComponent("tones.mp3"), video = scratch.appendingPathComponent("podcast.mp4")
        let wave = try await PodcastWave(audio: audio)
        try require(abs(wave.duration - 3) < 0.1, "Sai thời lượng: \(wave.duration)")
        try await PodcastVideo.write(audio: audio, size: CGSize(width: 1080, height: 1920), to: video) { _ in }
        let source = try await SourceVideo(url: video)
        try require(abs(source.bounds.duration - wave.duration) < 0.05, "Hình và tiếng dài khác nhau.")
        let scene = PodcastScene(voice: "tones", avatar: nil, avatarMedia: nil, wave: try await PodcastWave(audio: video))
        let whole = CutTimeline(source: source.bounds, speech: [], minimumPause: nil)
        let made = scratch.appendingPathComponent("podcast-export.mp4")
        // Cutting the start must move the bars together with the sound.
        for (size, start) in [(OutputSize.fullHD, 0.0), (.landscape, 0.4)] {
            var edits = VideoEdits()
            if start > 0 { edits.deletions = [Span(start: 0, end: start)] }
            let edit = try VideoEdit(source: source, timeline: whole.applying(edits), captions: [], size: size,
                                     framing: .fill, podcast: scene)
            try await edit.export(to: made) { _ in }
            let result = try await SourceVideo(url: made)
            try require(result.originalOutputDimensions == size.dimensions, "Sai cỡ hình.")
            let bars = switches(try await brightness(of: made)), sound = switches(try await loudness(of: made))
            try require(bars.count == 4 && sound.count == 4, "Cần đúng hai lần bật và tắt: \(bars) \(sound)")
            try require(abs(sound[0] - Int((1 - start) * 30)) <= 2, "Sai chỗ cắt: \(sound)")
            for (index, pair) in zip(bars, sound).enumerated() {
                // The bars fall slowly on purpose, so the end may come a little later.
                let late = index % 2 == 0 ? 2 : 5
                try require(pair.0 - pair.1 >= -2 && pair.0 - pair.1 <= late, "Sóng lệch tiếng: \(bars) \(sound)")
            }
        }
        print("PASS  Sóng podcast bật và tắt đúng lúc với âm thanh trong MP4, kể cả sau khi cắt")
        try await editing(audio: audio, scratch: scratch)

        let stopped = scratch.appendingPathComponent("stopped.mp4")
        let job = Task {
            try await PodcastVideo.write(audio: audio, size: CGSize(width: 1080, height: 1920), to: stopped) { _ in }
        }
        job.cancel()
        do {
            try await job.value
            throw CutError.message("Việc tạo podcast phải dừng khi bấm hủy.")
        } catch is CancellationError {}
        try require(!FileManager.default.fileExists(atPath: stopped.path), "Hủy phải xóa tệp dở dang.")
        print("PASS  Hủy tạo podcast không để lại tệp dở dang")
    }

    /// Adds, removes and replaces the picture and the voice, then opens the saved project again.
    @MainActor
    private static func editing(audio: URL, scratch: URL) async throws {
        PodcastLayout.last = PodcastLayout()  // An earlier run may have left another look.
        defer { PodcastLayout.last = PodcastLayout() }
        let store = ProjectStore(directory: scratch.appendingPathComponent("podcast-projects", isDirectory: true))
        let editor = EditorModel(projectStore: store)
        func settle() async throws {
            for _ in 0..<1500 where editor.busy { try await Task.sleep(for: .milliseconds(20)) }
            try require(!editor.busy && editor.error == nil, editor.error ?? "Cut bận quá lâu.")
        }
        let red = scratch.appendingPathComponent("red.png")
        let canvas = CGContext(data: nil, width: 90, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: 90, height: 60))
        let file = CGImageDestinationCreateWithURL(red as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(file, canvas.makeImage()!, nil)
        try require(CGImageDestinationFinalize(file), "Không tạo được ảnh thử.")

        let draft = PodcastDraft(voice: "tones", video: try await PodcastDraft.makeVideo(audio: audio, size: .fullHD) { _ in },
                                 avatar: red, picture: nil)
        editor.open(draft.video, size: .fullHD, framing: .fill, autoCaptions: false, podcast: draft)
        try await settle()
        try require(editor.hasVoice && editor.podcastPicture == nil && editor.podcast?.avatar != nil, "Podcast mở thiếu phần.")
        try require(!FileManager.default.fileExists(atPath: draft.video.path), "Còn sót video tạm.")
        try require(try await corner(editor)[0] < 40, "Nền phải tối khi chưa có hình.")

        // A podcast can always change between the YouTube size and the Shorts size.
        for size in [OutputSize.landscape, .fullHD] {
            try require(editor.outputSizes.contains(size), "Podcast thiếu cỡ \(size.label).")
            editor.size = size
            try require(editor.player.currentItem?.videoComposition?.renderSize == size.dimensions, "Podcast không đổi sang \(size.label).")
        }
        editor.setPicture(red)
        try require(editor.selection == .picture, "Hình mới phải được chọn.")
        let color = try await corner(editor)
        try require(color[0] > 200 && color[1] < 60, "Không thấy hình nền: \(color)")
        editor.deleteSelection()
        try require(editor.podcastPicture == nil, "Chưa xóa được hình.")
        try require(try await corner(editor)[0] < 40, "Hình đã xóa vẫn còn trong video.")
        editor.undo()
        try require(editor.podcastPicture != nil, "Hoàn tác phải trả lại hình.")

        try await looks(editor, picture: red)

        editor.select(.voice)
        editor.deleteSelection()
        try require(!editor.hasVoice && editor.duration == 0, "Chưa xóa được giọng.")
        editor.undo()
        try require(editor.hasVoice, "Hoàn tác phải trả lại giọng.")
        editor.select(.voice)
        editor.deleteSelection()
        let other = scratch.appendingPathComponent("voice-sample.aiff")
        editor.replaceVoice(with: other)
        try await settle()
        let length = try await PodcastWave(audio: other).duration
        try require(editor.podcast?.voice == "voice-sample" && abs(editor.duration - length) < 0.1, "Giọng mới sai: \(editor.duration)")
        try require(editor.podcastPicture != nil && editor.podcast?.avatar != nil, "Thay giọng làm mất hình.")

        try require(editor.flushProject(force: true), editor.error ?? "Không lưu được.")
        let again = EditorModel(projectStore: store)
        again.openProject(try store.list()[0].id)
        for _ in 0..<500 where again.busy { try await Task.sleep(for: .milliseconds(20)) }
        try require(again.podcast?.voice == "voice-sample" && again.podcastPicture?.title == "red" && again.podcast?.avatar != nil
                    && abs(again.duration - length) < 0.1, "Mở lại dự án podcast bị thiếu: \(again.error ?? "")")
        try require(again.podcastLayout == editor.podcastLayout && again.podcastLayout.template == .paper
                    && again.podcastLayout.title == "Kiệt sức", "Mở lại dự án mất mẫu nền hoặc chữ.")
        print("PASS  Thêm, xóa, hoàn tác và thay hình nền, giọng đọc; mở lại dự án còn đủ")
    }

    /// Templates, words and the avatar's place and size.
    @MainActor
    private static func looks(_ editor: EditorModel, picture: URL) async throws {
        editor.select(.picture)
        editor.deleteSelection()
        var layout = editor.podcastLayout
        layout.template = .paper
        editor.setPodcastLayout(layout)
        try require(try await corner(editor)[0] > 200, "Mẫu nền sáng không hiện.")
        layout.position = CGPoint(x: 0, y: 0)
        layout.scale = 2
        editor.setPodcastLayout(layout)
        editor.undo()
        try require(editor.podcastLayout.position == nil && editor.podcastLayout.template == .paper, "Chưa hoàn tác được chỗ của avatar.")
        editor.setPodcastText(episode: "Episode 1", title: "Kiệt sức")
        editor.setPicture(picture)

        for size in [CGSize(width: 1920, height: 1080), CGSize(width: 1080, height: 1920), CGSize(width: 1080, height: 1080),
                     CGSize(width: 1080, height: 1350)] {
            for template in PodcastTemplate.allCases {
                for spot in [nil, CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0.5, y: 0.5)] {
                    for scale in [0.5, 1, 2] {
                        let layout = PodcastLayout(template: template, position: spot, scale: scale, episode: "Episode 1", title: "Kiệt sức")
                        let area = layout.avatarArea(in: size)
                        try require(CGRect(origin: .zero, size: size).insetBy(dx: -1, dy: -1).contains(area), "Avatar ra ngoài hình: \(area)")
                        guard spot == nil, scale == 1 else { continue }
                        let place = layout.captionPlace(in: size), line = size.width * 0.11
                        let words = CGRect(x: place.x - size.width * 0.12, y: size.height - place.y - line, width: size.width * 0.24, height: line)
                        try require(!words.intersects(area) && words.minY >= 0 && words.maxY <= size.height, "Phụ đề đè lên avatar: \(template) \(size)")
                    }
                }
            }
        }
        print("PASS  Đổi mẫu nền, chữ, chỗ và cỡ avatar; avatar không ra ngoài, phụ đề không đè avatar")
    }

    @MainActor
    private static func corner(_ editor: EditorModel) async throws -> [UInt8] {
        guard let item = editor.player.currentItem else { throw CutError.message("Không có video.") }
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.videoComposition = item.videoComposition
        let image = try await generator.image(at: CMTime(value: 1, timescale: 2)).image
        var pixel = [UInt8](repeating: 0, count: 4)
        let canvas = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.draw(image.cropping(to: CGRect(x: 40, y: 40, width: 1, height: 1))!, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel
    }

    /// Frame numbers where the values cross the middle between their lowest and highest.
    private static func switches(_ values: [Double]) -> [Int] {
        let middle = ((values.min() ?? 0) + (values.max() ?? 0)) / 2
        return values.indices.dropFirst().filter { (values[$0] > middle) != (values[$0 - 1] > middle) }
    }

    private static func brightness(of file: URL) async throws -> [Double] {
        try await read(file, .video, [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]) { sample in
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { return [] }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            let bytes = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
            return [stride(from: 0, to: row * height, by: 3).reduce(0.0) { $0 + Double(bytes[$1]) }]
        }
    }

    private static func loudness(of file: URL) async throws -> [Double] {
        let samples: [Double] = try await read(file, .audio, [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
        ]) { sample in
            guard let block = CMSampleBufferGetDataBuffer(sample) else { return [] }
            var values = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: values.count * 4, destination: &values)
            return values.map(Double.init)
        }
        return stride(from: 0, to: samples.count - 1600, by: 1600).map { start in
            samples[start..<start + 1600].reduce(0) { $0 + abs($1) }
        }
    }

    private static func read(_ file: URL, _ type: AVMediaType, _ settings: [String: Any],
                             _ values: (CMSampleBuffer) -> [Double]) async throws -> [Double] {
        let asset = AVURLAsset(url: file)
        guard let track = try await asset.loadTracks(withMediaType: type).first else { throw CutError.message("MP4 thiếu track.") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        reader.startReading()
        var result: [Double] = []
        while let sample = output.copyNextSampleBuffer() { result += values(sample) }
        return result
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw CutError.message(message) }
    }
}
