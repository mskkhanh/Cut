import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// Measures the bars in the finished MP4 against the sound in the same MP4.
enum PodcastTest {
    static func run(resources: URL, scratch: URL) async throws {
        let folder = resources.appendingPathComponent("Podcast", isDirectory: true)
        PodcastArt.templateFolder = folder
        try photos(in: folder)
        let audio = scratch.appendingPathComponent("tones.mp3"), video = scratch.appendingPathComponent("podcast.mp4")
        let wave = try await PodcastWave(audio: audio)
        try require(abs(wave.duration - 3) < 0.1, "Sai thời lượng: \(wave.duration)")
        try await PodcastVideo.write(audio: audio, size: CGSize(width: 1080, height: 1920), to: video) { _ in }
        let source = try await SourceVideo(url: video)
        try require(abs(source.bounds.duration - wave.duration) < 0.05, "Hình và tiếng dài khác nhau.")
        let scene = PodcastScene(voice: "tones", avatar: nil, avatarMedia: nil, wave: try await PodcastWave(audio: video))
        try stillBackgrounds(wave: scene.wave)
        try centeredWords()
        try sentenceCaptions()
        try sentencePodcastLayout()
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

    private static func photos(in folder: URL) throws {
        let photos: [(PodcastTemplate, String)] = [
            (.space, "space"), (.lake, "lake"), (.tree, "tree"), (.boat, "boat"), (.horizon, "horizon"), (.waves, "sea"), (.lines, "dune"),
            (.studio, "studio"), (.rings, "rings"), (.dots, "dots"), (.beam, "beam"),
        ]
        for (_, name) in photos {
            for shape in ["wide", "tall"] {
                let file = folder.appendingPathComponent("\(name)-\(shape).jpg")
                guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int else {
                    throw CutError.message("Thiếu hoặc không đọc được \(file.lastPathComponent).")
                }
                try require(min(width, height) >= 940, "Cạnh ngắn của \(file.lastPathComponent) phải từ 940 pixel.")
            }
        }
        for size in [CGSize(width: 320, height: 180), CGSize(width: 180, height: 320), CGSize(width: 180, height: 180)] {
            let plain = try PodcastArt(size: size, avatar: nil, background: nil)
            for (template, _) in photos {
                let art = try PodcastArt(size: size, avatar: nil, background: nil, layout: PodcastLayout(template: template))
                guard let pixels = art.base.dataProvider?.data, let plainPixels = plain.base.dataProvider?.data else {
                    throw CutError.message("Không đọc được nền podcast.")
                }
                try require(!CFEqual(pixels, plainPixels), "Nền \(template) giống nền Plain ở cỡ \(size).")
            }
        }
        print("PASS  Mười một mẫu có đủ ảnh nền ngang và dọc, hiện ảnh ở cả khung vuông")
    }

    private static func stillBackgrounds(wave: PodcastWave) throws {
        let size = CGSize(width: 320, height: 180)
        let bounds = CGRect(origin: .zero, size: size)
        let context = CIContext()
        let color = CGColorSpace(name: CGColorSpace.sRGB)!
        func pixels(_ frame: CIImage?, in bounds: CGRect) throws -> [UInt8] {
            guard let frame else { throw CutError.message("Không vẽ được khung podcast.") }
            let row = Int(bounds.width) * 4
            var bytes = [UInt8](repeating: 0, count: row * Int(bounds.height))
            bytes.withUnsafeMutableBytes {
                context.render(frame, toBitmap: $0.baseAddress!, rowBytes: row, bounds: bounds, format: .RGBA8, colorSpace: color)
            }
            return bytes
        }
        for template in PodcastTemplate.allCases {
            let layout = PodcastLayout(template: template)
            let art = try PodcastArt(size: size, avatar: nil, background: nil, layout: layout)
            let podcast = VideoInstruction.Podcast(art: art, wave: wave, start: 0)
            let quiet = podcast.frame(at: 0.3), loud = podcast.frame(at: 1.25)
            let spot = layout.avatarArea(in: size)
            let bars = CGRect(x: spot.minX, y: size.height - spot.maxY, width: spot.width, height: spot.height)
            try require(try pixels(quiet, in: bars) != pixels(loud, in: bars), "Sóng âm phải đổi theo tiếng ở mẫu \(template).")
            let outside = [CGRect(x: 0, y: 0, width: bars.minX, height: bounds.height),
                           CGRect(x: bars.maxX, y: 0, width: bounds.width - bars.maxX, height: bounds.height),
                           CGRect(x: bars.minX, y: 0, width: bars.width, height: bars.minY),
                           CGRect(x: bars.minX, y: bars.maxY, width: bars.width, height: bounds.height - bars.maxY)]
            for region in outside where !region.isEmpty {
                try require(try pixels(quiet, in: region) == pixels(loud, in: region), "Nền mẫu \(template) đổi giữa 0,3 và 1,25 giây.")
            }
        }
        print("PASS  Cả mười hai mẫu giữ nguyên nền giữa hai mốc, sóng vẫn đổi theo tiếng")
    }

    private static func centeredWords() throws {
        func ink(_ art: PodcastArt) throws -> [CGRect] {
            let width = Int(art.size.width), height = Int(art.size.height)
            guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let pixels = canvas.data?.assumingMemoryBound(to: UInt8.self) else {
                throw CutError.message("Không đọc được điểm ảnh podcast.")
            }
            canvas.draw(art.base, in: CGRect(origin: .zero, size: art.size))
            var lines: [CGRect] = []
            for y in 0..<height {
                let row = UnsafeBufferPointer(start: pixels + y * width, count: width)
                guard let first = row.firstIndex(where: { $0 > 110 }), let last = row.lastIndex(where: { $0 > 110 }) else { continue }
                let ink = CGRect(x: first, y: y, width: last - first + 1, height: 1)
                if let previous = lines.last, ink.minY - previous.maxY <= 8 {
                    lines[lines.count - 1] = previous.union(ink)
                } else {
                    lines.append(ink)
                }
            }
            return lines
        }
        let titles = [("Hôm nay", 1), ("More time for good work", 2)]
        for size in [CGSize(width: 1080, height: 1920), CGSize(width: 1080, height: 1350), CGSize(width: 1080, height: 1080)] {
            for (title, count) in [("", 0)] + titles {
                for episode in ["", "Tập 8"] {
                    let defaultY = PodcastLayout().avatarArea(in: size).midY / size.height
                    for position in [nil, CGPoint(x: 0.18, y: defaultY)] {
                        let layout = PodcastLayout(position: position, episode: episode, title: title)
                        let art = try PodcastArt(size: size, avatar: nil, background: nil, layout: layout, isCover: position != nil)
                        let lines = try ink(art), note = "\(size), chữ «\(title)», tập «\(episode)», avatar \(layout.avatarArea(in: size))"
                        // A longer title may still fit on one line.
                        try require(lines.count >= min(count, 1) + 1 && lines.count <= count + 1, "Sai số dòng chữ và micro: \(note).")
                        for line in lines {
                            try require(abs(line.midX - size.width / 2) <= 3, "Chữ hoặc cụm micro lệch giữa: \(note), \(line).")
                            let caption = layout.captionArea(in: size)
                            let captionFromTop = CGRect(x: caption.minX, y: size.height - caption.maxY, width: caption.width, height: caption.height)
                            try require(!line.intersects(layout.avatarArea(in: size)) && !line.intersects(captionFromTop),
                                        "Chữ đè lên avatar hoặc phụ đề: \(note).")
                        }
                        if lines.count == 3 {
                            let first = lines[1].width, last = lines[2].width
                            try require(min(first, last) >= max(first, last) * 0.65, "Tiêu đề xuống dòng thiếu cân đối: \(note).")
                        }
                    }
                }
            }
        }
        let wide = CGSize(width: 1920, height: 1080)
        for (title, _) in titles {
            for episode in ["", "Tập 8"] {
                let layout = PodcastLayout(episode: episode, title: title)
                let art = try PodcastArt(size: wide, avatar: nil, background: nil, layout: layout)
                let lines = try ink(art)
                let edge = layout.textArea(in: wide).minX
                try require(lines.count >= 2 && lines.allSatisfy { abs($0.minX - edge) <= 16 },
                            "Micro, số tập và tiêu đề phải giữ lề trái ở khổ ngang: \(title).")
            }
        }
        print("PASS  Điểm ảnh chữ và cụm micro nằm giữa khổ 9:16, 4:5, 1:1 và giữ lề trái ở 16:9")
    }

    private static func sentenceCaptions() throws {
        let layout = SentenceLayout(size: OutputSize.landscape.dimensions)
        let timeline = CutTimeline(source: Span(start: 0, end: 20), speech: [], minimumPause: nil)
        let clip = timeline.clips[0]
        func word(_ text: String, _ start: Double, _ marks: String? = nil) -> Caption {
            Caption(text: text, span: Span(start: start, end: start + 0.12), trailingPunctuation: marks)
        }
        func texts(_ sentences: [CaptionSentence]) -> [[String]] {
            sentences.map { $0.lines.flatMap { $0.map(\.text) } }
        }
        let punctuated = [word("Xin", 0.3, ""), word("chào", 0.5, "!"), word("Hôm", 0.7, ""), word("nay", 0.9, "…"),
                          word("Về", 1.1, ""), word("nhà", 1.4, "."), word("Đâu", 1.8, "?")]
        let sentences = layout.sentences(punctuated, in: clip)
        try require(texts(sentences) == [["Xin", "chào!"], ["Hôm", "nay…"], ["Về", "nhà."], ["Đâu?"]],
                    "Dấu chấm, hỏi, than và chấm lửng phải kết thúc câu.")
        try require(abs(sentences[0].span.start - 0.17) < 0.001 && abs(sentences[0].span.end - 0.62) < 0.001
                    && abs(sentences[3].span.end - 2.52) < 0.001,
                    "Mốc mờ đầu câu và giữ cuối câu không đúng.")
        let oldJSON = #"{"id":"AB7EF90C-6F54-4D32-9D61-7130C64184D9","text":"cũ","span":{"start":0.3,"end":0.42},"confidence":1,"needsReview":false,"suggestions":[]}"#
        let old = try JSONDecoder().decode(Caption.self, from: Data(oldJSON.utf8))
        let legacy = [old, word("tiếp", 0.48), word("Tên", 0.72), word("khác", 1.10)]
        try require(old.trailingPunctuation == nil && texts(layout.sentences(legacy, in: clip)) == [["cũ", "tiếp"], ["Tên"], ["khác"]],
                    "Phụ đề cũ phải đọc được và tách theo khoảng nghỉ hoặc chữ hoa.")
        try require(texts(layout.sentences([word("đang", 0.3, ""), word("kể", 0.75, ".")], in: clip)) == [["đang", "kể."]],
                    "Câu có dấu câu phải giữ các khoảng nghỉ ngắn.")

        let long = (0..<46).map { word("chuyện", 0.3 + Double($0) * 0.18, $0.isMultiple(of: 4) ? "," : "") }
        let parts = layout.sentences(long, in: clip)
        try require(parts.count > 1 && parts.allSatisfy { $0.lines.count <= 2 && $0.lines.flatMap { $0 }.count >= 3 }
                    && texts(parts).flatMap { $0 } == long.map { $0.text + ($0.trailingPunctuation ?? "") },
                    "Câu dài phải chia vừa hai dòng và giữ đủ chữ, không sót đoạn lẻ.")
        try require(parts.dropLast().contains { $0.lines.last?.last?.punctuation == "," }, "Cần ưu tiên chỗ có dấu phẩy khi chia câu dài.")
        let tall = SentenceLayout(size: OutputSize.fullHD.dimensions)
        try require(tall.sentences(long, in: clip).allSatisfy { $0.lines.count <= 3 }, "Khổ dọc chỉ được có tối đa ba dòng.")

        var edits = VideoEdits()
        edits.deletions = [Span(start: 0.64, end: 1.04)]
        let cut = timeline.applying(edits)
        let kept = cut.clips.flatMap { layout.sentences(punctuated, in: $0) }
        try require(texts(kept) == [["Xin", "chào!"], ["Về", "nhà."], ["Đâu?"]], "Câu phụ đề chứa chữ đã bị cắt.")
        edits.splits = [1.3]
        let split = timeline.applying(edits)
        let cutSentence = split.clips.flatMap { layout.sentences(punctuated, in: $0) }
        try require(texts(cutSentence) == [["Xin", "chào!"], ["Về"], ["nhà."], ["Đâu?"]],
                    "Điểm chia clip phải ngắt câu đang chạy.")
        let recording = CutTimeline(source: Span(start: 0, end: 1), speech: [], minimumPause: nil), id = UUID()
        let mixed = timeline.inserting(recording, id: id, at: .before(recordingID: nil, sourceTime: 1.3, primaryTime: 1.3))
        var inserted = word("Mới", 0.3, ".")
        inserted.recordingID = id
        let mixedSentences = mixed.clips.flatMap { layout.sentences(punctuated + [inserted], in: $0) }
        try require(texts(mixedSentences) == [["Xin", "chào!"], ["Hôm", "nay…"], ["Về"], ["Mới."], ["nhà."], ["Đâu?"]],
                    "Câu không được kéo qua bản ghi chèn hoặc lấy chữ của bản ghi khác.")

        let color = CGColorSpace(name: CGColorSpace.sRGB)!, context = CIContext()
        // Two equally wide words, so that each one stays in its half of the picture.
        let sample = layout.sentences([word("MỘT", 1, ""), word("MỘT", 1.5, "")], in: clip)[0]
        guard let pictures = SentencePictures(sample, layout: layout, context: context, colorSpace: color) else {
            throw CutError.message("Không vẽ được phụ đề Sentence.")
        }
        func pixels(_ time: Double, x: CGFloat) -> [UInt8] {
            let bounds = CGRect(x: x, y: layout.band.minY, width: layout.band.width / 2, height: layout.band.height).integral
            let stride = Int(bounds.width) * 4
            var data = [UInt8](repeating: 0, count: stride * Int(bounds.height))
            let frame = pictures.image(at: time, during: sample.span)
                .composited(over: CIImage(color: .black).cropped(to: bounds))
            data.withUnsafeMutableBytes {
                context.render(frame, toBitmap: $0.baseAddress!, rowBytes: stride, bounds: bounds, format: .RGBA8, colorSpace: color)
            }
            return Swift.stride(from: 0, to: data.count, by: 4).map { data[$0] }
        }
        let firstX = layout.band.minX, secondX = layout.band.midX
        let dim = pixels(0.98, x: firstX), rising = pixels(1.06, x: firstX), bright = pixels(1.2, x: firstX)
        let firstPeak = dim.max() ?? 0, risingPeak = rising.max() ?? 0, brightPeak = bright.max() ?? 0
        try require(firstPeak > 65 && firstPeak < 195 && firstPeak < risingPeak && risingPeak < brightPeak && brightPeak > 240,
                    "Chữ chưa đọc phải mờ và sáng dần khi đọc.")
        try require(pixels(0.98, x: secondX) == pixels(1.2, x: secondX) && (pixels(1.67, x: secondX).max() ?? 0) > 240
                    && pixels(1.2, x: firstX) == pixels(1.67, x: firstX),
                    "Chữ sáng phải đứng yên, giữ sáng và không làm đổi chữ bên cạnh.")
        try require(zip(dim, bright).allSatisfy { $1 < 230 || $0 > 110 },
                    "Điểm ảnh sáng phải trùng vị trí của chữ mờ.")
        print("PASS  Sentence giữ dấu câu, ngắt theo khoảng nghỉ và điểm cắt, chia câu dài và tô sáng đúng mốc")
    }

    private static func sentencePodcastLayout() throws {
        for shape in [OutputSize.landscape, .fullHD, .portrait, .square] {
            let size = shape.dimensions, sentence = SentenceLayout(size: size)
            let band = CGRect(x: sentence.band.minX, y: size.height - sentence.band.maxY,
                              width: sentence.band.width, height: sentence.band.height)
            for title in ["Kiệt sức", String(repeating: "Bắt đầu lại từ những việc nhỏ ", count: 8)] {
                for scale in [0.5, 1, 2] {
                    for position in [nil, CGPoint(x: 0.1, y: 0.98), CGPoint(x: 0.94, y: 0.02)] {
                        let layout = PodcastLayout(position: position, scale: scale, episode: "Tập một", title: title)
                        let words = layout.textArea(in: size, sentence: sentence)
                        let avatar = layout.avatarArea(in: size, sentence: sentence)
                        try require(!words.intersects(avatar) && max(words.maxY, avatar.maxY) < band.minY,
                                    "Tiêu đề, avatar, sóng hoặc vùng Sentence chồng nhau ở \(shape.ratio), cỡ \(scale).")
                        try require(layout.radius(in: size, sentence: sentence) <= layout.radius(in: size) * 0.72 + 0.01,
                                    "Avatar trong video Sentence chưa thu nhỏ.")
                        if shape == .landscape {
                            try require(words.maxX < avatar.minX, "Tiêu đề phải ở bên trái avatar trong khổ ngang.")
                        } else {
                            try require(words.maxY < avatar.minY && abs(words.midX - size.width / 2) < 0.01,
                                        "Tiêu đề phải căn giữa trên avatar trong khổ đứng hoặc vuông.")
                        }
                        let art = try PodcastArt(size: size, avatar: nil, background: nil, layout: layout, sentence: sentence)
                        try require(art.captionArea == sentence.band, "Khung dựng phải dùng đúng vùng Sentence.")
                    }
                }
            }
            if shape == .fullHD {
                try require(sentence.band.minY >= size.height * 0.18, "Câu phụ đề đè lên vùng nút dưới video dọc.")
            }
        }
        print("PASS  Bốn khổ podcast chừa đủ vùng cho câu phụ đề, kể cả khi kéo avatar hoặc đổi cỡ")
    }

    /// Adds, removes and replaces the picture and the voice, then opens the saved project again.
    @MainActor
    private static func editing(audio: URL, scratch: URL) async throws {
        let previousLook = UserDefaults.standard.data(forKey: "podcastLayout")
        defer { UserDefaults.standard.set(previousLook, forKey: "podcastLayout") }
        let position = CGPoint(x: 0.66, y: 0.57)
        PodcastLayout.last = PodcastLayout(template: .studio, position: position, scale: 1.4, episode: "Episode 4", title: "Cũ")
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
        editor.captionStyle = .pop
        editor.open(draft.video, size: .fullHD, framing: .fill, autoCaptions: false, podcast: draft)
        try await settle()
        try require(editor.captionStyle == .sentence && !editor.captionsApplied && editor.podcastSentenceLayout == nil,
                    "Podcast mới phải chọn Sentence; bố cục chỉ đổi khi áp phụ đề.")
        try require(editor.hasVoice && editor.podcastPicture == nil && editor.podcast?.avatar != nil, "Podcast mở thiếu phần.")
        let initial = editor.podcastLayout
        try require(initial.template == .studio && initial.position == position && initial.episode == "Episode 4"
                    && initial.title.isEmpty && initial.scale == nil && initial.effectiveScale(in: OutputSize.landscape.dimensions) == 0.7
                    && initial.effectiveScale(in: OutputSize.fullHD.dimensions) == 1, "Podcast mới phải lấy cỡ avatar mặc định theo khổ hình.")
        editor.setPodcastLayout(PodcastLayout())
        try require(!FileManager.default.fileExists(atPath: draft.video.path), "Còn sót video tạm.")
        try require(try await corner(editor)[0] < 40, "Nền phải tối khi chưa có hình.")
        try projectThumbnails(editor)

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

        let settings = PresetSettings(size: .fullHD, framing: .fill, captionStyle: .yellow, captionsApplied: false,
                                      filter: .original, minimumPause: 0.65, pauseThreshold: nil)
        editor.applyPreset(CutPreset(name: "Chữ vàng", settings: settings, music: .clips([])))
        try await settle()
        try require(editor.captionStyle == .yellow, "Preset phải đặt được kiểu phụ đề cho podcast.")
        try await looks(editor, picture: red)
        try require(editor.captionStyle == .yellow, "Thay hình nền phải giữ kiểu phụ đề.")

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
        try require(editor.captionStyle == .yellow, "Thay giọng phải giữ kiểu phụ đề.")

        editor.setPodcastText(title: " \t\n ")
        try require(editor.flushProject(force: true), editor.error ?? "Không lưu được.")
        let listed = try store.list()
        try require(listed.first?.name == "voice-sample" && editor.windowTitle == "voice-sample",
                    "Tiêu đề trống phải dùng tên giọng hiện tại ở thẻ và thanh tiêu đề.")
        editor.setPodcastText(title: "  Kiệt\n\t sức  ")
        try require(editor.flushProject(force: true), editor.error ?? "Không lưu được.")
        let named = try store.list()
        try require(named.first?.name == "Kiệt sức" && editor.windowTitle == "Kiệt sức",
                    "Thẻ và thanh tiêu đề phải lấy tiêu đề podcast đã gộp khoảng trắng.")
        editor.setPodcastText(title: "Kiệt sức")
        var explicit = editor.podcastLayout
        explicit.scale = 1
        editor.setPodcastLayout(explicit)
        try require(editor.flushProject(force: true), editor.error ?? "Không lưu được.")
        let again = EditorModel(projectStore: store)
        again.openProject(try store.list()[0].id)
        for _ in 0..<500 where again.busy { try await Task.sleep(for: .milliseconds(20)) }
        try require(again.podcast?.voice == "voice-sample" && again.podcastPicture?.title == "red" && again.podcast?.avatar != nil
                    && abs(again.duration - length) < 0.1, "Mở lại dự án podcast bị thiếu: \(again.error ?? "")")
        try require(again.podcastLayout == editor.podcastLayout && again.podcastLayout.template == .horizon
                    && again.podcastLayout.title == "Kiệt sức" && again.podcastLayout.effectiveScale(in: OutputSize.landscape.dimensions) == 1,
                    "Mở lại dự án mất mẫu nền, chữ hoặc cỡ avatar 100% đã chọn.")
        try require(again.captionStyle == .yellow, "Mở lại podcast phải giữ kiểu phụ đề đã chọn.")
        try await captions(store, scratch: scratch)
        print("PASS  Thêm, xóa, hoàn tác và thay hình nền, giọng đọc; mở lại dự án còn đủ")
    }

    @MainActor
    private static func projectThumbnails(_ editor: EditorModel) throws {
        func showCard() throws -> (ProjectSummary, CGImage) {
            editor.showProjectBrowser()
            guard let project = editor.projects.first,
                  let source = CGImageSourceCreateWithURL(project.thumbnail as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw CutError.message("Thẻ dự án phải có ảnh ngay khi mở Projects.")
            }
            editor.openProject(project.id)
            return (project, image)
        }
        let (_, tall) = try showCard()
        try require(tall.width == 480 && tall.height == 853, "Ảnh thẻ podcast dọc phải giữ đúng tỷ lệ 9:16.")
        editor.size = .landscape
        let (project, wide) = try showCard()
        try require(wide.width == 480 && wide.height == 270, "Ảnh thẻ podcast ngang phải giữ đúng tỷ lệ 16:9.")
        let plain = try Data(contentsOf: project.thumbnail)
        var layout = editor.podcastLayout
        layout.template = .horizon
        editor.setPodcastLayout(layout)
        try require(editor.flushProject(), editor.error ?? "Không lưu được.")
        try require(try Data(contentsOf: project.thumbnail) == plain, "Tự lưu không cần vẽ lại ảnh thẻ.")
        let (changed, image) = try showCard()
        try require(image.width == wide.width && image.height == wide.height && Data(contentsOf: changed.thumbnail) != plain,
                    "Đổi mẫu phải đổi ảnh thẻ ngay khi trở về Projects.")
        editor.setPodcastLayout(PodcastLayout())
        editor.size = .fullHD
        print("PASS  Ảnh thẻ podcast giữ tỷ lệ và đổi theo mẫu khi mở Projects")
    }

    /// Exporting a podcast saves its covers, and never replaces older ones.
    @MainActor
    private static func covers(_ editor: EditorModel, scratch: URL, card: URL) async throws {
        let folder = scratch.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        editor.coverFolder = folder
        var firstCovers: [Data] = []
        let firstCard = try Data(contentsOf: card)
        for round in 1...2 {
            editor.captionStyle = round == 1 ? .outline : .sentence
            try require(editor.captionsApplied && (editor.podcastSentenceLayout != nil) == (round == 2),
                        "Cần xuất thử với phụ đề đã áp ở cả hai kiểu.")
            var files: [URL]?
            editor.export(VideoExportJob.plan(sizes: [.landscape], name: "cover", folder: scratch)) { files = $0 }
            for _ in 0..<1500 where files == nil { try await Task.sleep(for: .milliseconds(20)) }
            try require(files?.count == 1 && editor.error == nil, editor.error ?? "Không xuất được podcast.")
            guard let covers = editor.exportedCovers else { throw CutError.message("Xuất podcast mà không có ảnh bìa.") }
            let bytes = try [covers.youtube, covers.spotify].map { try Data(contentsOf: $0) }
            if round == 1 { firstCovers = bytes }
            try require(bytes == firstCovers, "Bật Sentence làm đổi byte ảnh bìa đã xuất.")
            try require(editor.flushProject(force: true) && (try Data(contentsOf: card)) == firstCard,
                        "Bật Sentence làm đổi byte ảnh thẻ dự án.")
            let ending = round == 1 ? "" : " (2)"
            try require([covers.youtube, covers.spotify].map(\.lastPathComponent)
                        == ["YouTube", "Spotify"].map { "Episode 1 Kiệt sức - \($0)\(ending).jpg" }, "Sai tên ảnh bìa: \(covers)")
            for (file, width, height, limit) in [(covers.youtube, 1280, 720, 2_000_000), (covers.spotify, 3000, 3000, 10_000_000)] {
                guard let source = CGImageSourceCreateWithURL(file as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                    throw CutError.message("Ảnh bìa hỏng.")
                }
                try require(image.width == width && image.height == height && (try Data(contentsOf: file)).count < limit, "Ảnh bìa sai cỡ: \(file.lastPathComponent)")
            }
        }
        print("PASS  Xuất podcast tạo ảnh bìa cho YouTube và Spotify, không ghi đè ảnh cũ")
    }

    /// Applies captions, takes them off, and checks that both survive reopening.
    @MainActor
    private static func captions(_ store: ProjectStore, scratch: URL) async throws {
        let entry = try store.list()[0], id = entry.id
        let file = store.folder(for: id).appendingPathComponent("project.json")
        var project = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        let word = Caption(text: "Khanh", span: Span(start: 0, end: 2), trailingPunctuation: "!")
        project["captions"] = [try JSONSerialization.jsonObject(with: JSONEncoder().encode(word))]
        project["captionsAligned"] = true
        project["primaryCaptionReady"] = true
        try JSONSerialization.data(withJSONObject: project).write(to: file)
        func open() async throws -> EditorModel {
            let editor = EditorModel(projectStore: store)
            editor.openProject(id)
            for _ in 0..<500 where editor.busy { try await Task.sleep(for: .milliseconds(20)) }
            try require(editor.visibleCaptions.count == 1, editor.error ?? "Thiếu phụ đề.")
            return editor
        }
        func shown(_ editor: EditorModel) -> Int {
            let instructions = editor.player.currentItem?.videoComposition?.instructions ?? []
            return instructions.compactMap { $0 as? VideoInstruction }.filter {
                $0.caption(at: 0.5) != nil || CaptionSentence.active(in: $0.sentences, at: 0.5) != nil
            }.count
        }
        var editor = try await open()
        try require(!editor.captionsApplied && shown(editor) == 0, "Phụ đề chưa áp mà đã hiện.")
        editor.applyCaptions()
        try require(editor.captionsApplied && shown(editor) == 1, "Áp phụ đề mà không hiện.")
        try require(editor.flushProject(force: true), "Không lưu được.")
        editor = try await open()
        try require(editor.captionsApplied && shown(editor) == 1, "Mở lại phải còn phụ đề đã áp.")
        try require(editor.visibleCaptions.first?.text == "Khanh" && editor.visibleCaptions.first?.trailingPunctuation == "!",
                    "Lưu và mở lại phải giữ dấu câu riêng với chữ trong danh sách.")
        try await covers(editor, scratch: scratch, card: entry.thumbnail)
        editor.removeCaptions()
        try require(!editor.captionsApplied && shown(editor) == 0 && editor.visibleCaptions.count == 1 && editor.canApplyCaptions,
                    "Gỡ phụ đề phải bỏ chữ khỏi video và giữ danh sách.")
        try require(editor.flushProject(force: true), "Không lưu được.")
        editor = try await open()
        try require(!editor.captionsApplied && shown(editor) == 0, "Mở lại mà phụ đề đã gỡ hiện lên.")
        editor.open(scratch.appendingPathComponent("fixture.mp4"), autoCaptions: false)
        for _ in 0..<500 where editor.busy { try await Task.sleep(for: .milliseconds(20)) }
        try require(editor.podcast == nil && editor.captionStyle == .outline && editor.error == nil,
                    "Video thường mở sau podcast phải mặc định dùng Bold Outline.")
        print("PASS  Áp và gỡ toàn bộ phụ đề, danh sách chữ còn nguyên sau khi mở lại")
    }

    /// Templates, words and the avatar's place and size.
    @MainActor
    private static func looks(_ editor: EditorModel, picture: URL) async throws {
        editor.select(.picture)
        editor.deleteSelection()
        var layout = editor.podcastLayout
        layout.template = .horizon
        editor.setPodcastLayout(layout)
        let old = try JSONDecoder().decode(PodcastLayout.self, from: Data(#"{"template":"paper","scale":1.2,"episode":"","title":"Cũ"}"#.utf8))
        try require(old.template == .studio && old.title == "Cũ" && old.scale == 1.2, "Dự án dùng mẫu trắng cũ phải mở với Studio.")
        let oldDefault = try JSONDecoder().decode(PodcastLayout.self, from: Data(#"{"template":"plain","scale":1,"episode":"","title":""}"#.utf8))
        try require(oldDefault.scale == nil && oldDefault.effectiveScale(in: OutputSize.landscape.dimensions) == 0.7,
                    "Cỡ 100% trong dự án cũ phải trở về mặc định theo khổ hình.")
        for template in PodcastTemplate.allCases {
            for title in ["", "Kiệt sức"] {
                let look = PodcastLayout(template: template, title: title)
                let light = try corners(PodcastArt(size: CGSize(width: 960, height: 540), avatar: nil, background: nil, layout: look))
                try require(light.average < 60, "Nền \(template) phải tối: \(light.average)")
                try require(title.isEmpty == (light.microphone > 150), "Micro ở góc chỉ hiện khi không có chữ: \(template) \(light.microphone)")
            }
        }
        layout.position = CGPoint(x: 0, y: 0)
        layout.scale = 2
        editor.setPodcastLayout(layout)
        editor.undo()
        try require(editor.podcastLayout.position == nil && editor.podcastLayout.template == .horizon, "Chưa hoàn tác được chỗ của avatar.")
        editor.setContinuousEdit(.podcastEpisode, editing: true)
        editor.setPodcastText(episode: "Episode")
        editor.setPodcastText(episode: "Episode 1")
        editor.setContinuousEdit(.podcastEpisode, editing: false)
        editor.setContinuousEdit(.podcastTitle, editing: true)
        editor.setPodcastText(title: "Kiệt")
        editor.setPodcastText(title: "Kiệt sức")
        editor.setContinuousEdit(.podcastTitle, editing: false)
        editor.undo()
        try require(editor.podcastLayout.title.isEmpty && editor.podcastLayout.episode == "Episode 1"
                    && editor.podcastLayout.template == .horizon, "Hoàn tác gõ tiêu đề phải giữ số tập và mẫu nền.")
        editor.undo()
        try require(editor.podcastLayout.episode.isEmpty && editor.podcastLayout.template == .horizon,
                    "Một lần hoàn tác phải trả lại số tập trước khi gõ.")
        editor.redo()
        editor.redo()
        editor.setPicture(picture)
        try require(editor.podcastTitle == "Episode 1: Kiệt sức", "Sai tên tập khi đăng.")

        let placements = [
            (CGSize(width: 1920, height: 1080), CGPoint(x: 0.77, y: 0.46), 1.5),
            (CGSize(width: 1080, height: 1920), CGPoint(x: 0.5, y: 0.58), 1.5),
            (CGSize(width: 1080, height: 1080), CGPoint(x: 0.5, y: 0.58), 0.85),
            (CGSize(width: 1080, height: 1350), CGPoint(x: 0.5, y: 0.56), 1.1),
        ]
        for (size, position, baseScale) in placements {
            for template in PodcastTemplate.allCases {
                for spot in [nil, CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0.5, y: 0.5)] {
                    for scale in [nil, 0.5, 1, 2] as [Double?] {
                        let layout = PodcastLayout(template: template, position: spot, scale: scale, episode: "Episode 1", title: "Kiệt sức")
                        let area = layout.avatarArea(in: size)
                        try require(CGRect(origin: .zero, size: size).insetBy(dx: -1, dy: -1).contains(area), "Avatar ra ngoài hình: \(area)")
                        let center = spot ?? position, reach = area.width / 2
                        let x = min(max(reach, center.x * size.width), size.width - reach).rounded()
                        let y = min(max(reach, center.y * size.height), size.height - reach).rounded()
                        try require(area.midX == x && area.midY == y, "Sai chỗ avatar của mẫu \(template) ở cỡ \(size).")
                        guard spot == nil, scale == nil else { continue }
                        let defaultScale = size.width > size.height ? 0.7 : 1
                        try require(layout.radius(in: size) == min(size.width, size.height) * 0.154 * (baseScale * defaultScale),
                                    "Sai cỡ avatar của mẫu \(template) ở cỡ \(size).")
                        let caption = layout.captionArea(in: size)
                        let words = CGRect(x: caption.minX, y: size.height - caption.maxY, width: caption.width, height: caption.height)
                        let text = layout.textArea(in: size)
                        try require(!words.intersects(area) && words.minY >= 0 && words.maxY <= size.height, "Phụ đề đè lên avatar: \(template) \(size)")
                        try require(!text.intersects(area) && !text.intersects(words), "Chữ của mẫu đè lên avatar hoặc phụ đề: \(template) \(size)")
                    }
                }
            }
        }
        let wide = OutputSize.landscape.dimensions
        for (size, scale) in [(CGSize(width: 320, height: 180), 0.7), (CGSize(width: 320, height: 320), 1.0)] {
            let cover = try PodcastArt(size: size, avatar: nil, background: nil, isCover: true)
            let explicit = try PodcastArt(size: size, avatar: nil, background: nil, layout: PodcastLayout(scale: scale), isCover: true)
            let changed = try PodcastArt(size: size, avatar: nil, background: nil, layout: PodcastLayout(scale: 0.86), isCover: true)
            try require(cover.base.dataProvider?.data == explicit.base.dataProvider?.data
                        && cover.base.dataProvider?.data != changed.base.dataProvider?.data,
                        "Ảnh bìa phải dùng cỡ avatar mặc định theo khổ hình.")
        }
        for x in [0.47, 0.53] {
            let layout = PodcastLayout(position: CGPoint(x: x, y: 0.5), scale: 2)
            let caption = layout.captionArea(in: wide)
            let avatar = layout.avatarArea(in: wide)
            let fitsBeside = x < 0.5 ? caption.minX >= avatar.maxX : caption.maxX <= avatar.minX
            try require(caption.minX >= 0 && caption.maxX <= wide.width && caption.width > 0 && fitsBeside,
                        "Phụ đề dài phải nằm trong phần hình còn trống cạnh avatar lớn.")
        }
        print("PASS  Đổi mẫu nền, chữ, chỗ và cỡ avatar; avatar không ra ngoài, phụ đề không đè avatar")
    }

    /// The average light of the whole picture, and the brightest spot where the corner microphone is.
    private static func corners(_ art: PodcastArt) throws -> (average: Int, microphone: Int) {
        guard let image = art.image(bars: ArraySlice([Float](repeating: 0, count: PodcastWave.bands))) else { throw CutError.message("Không vẽ được.") }
        var pixels = [UInt8](repeating: 0, count: 960 * 540)
        let canvas = CGContext(data: &pixels, width: 960, height: 540, bitsPerComponent: 8, bytesPerRow: 960,
                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: 960, height: 540))
        let spot = (32..<66).flatMap { row in (32..<56).map { Int(pixels[row * 960 + $0]) } }
        return (pixels.reduce(0) { $0 + Int($1) } / pixels.count, spot.max()!)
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
