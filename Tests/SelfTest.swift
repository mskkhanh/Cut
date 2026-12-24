import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

private actor SpeechProgress {
    private(set) var reported: [Span]?
    func receive(_ speech: [Span]) { reported = speech }
}

@main
enum SelfTest {
    static func main() async {
        setlinebuf(stdout)
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("FAIL  \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run() async throws {
        let inputs = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
        guard inputs.count == 4 || inputs.count == 6 else {
            throw CutError.message("Usage: SelfTest resources fixture no-audio scratch [sample output]")
        }
        // Scripts/test.sh runs the three parts at the same time. They share only fixtures.
        let part = ProcessInfo.processInfo.environment["CUT_TEST_PART"]
        if part == nil || part == "voice" {
            try await VoiceTest.run(resources: inputs[0], video: inputs[1], scratch: inputs[3])
        }
        if part == "voice" { return }
        if part != "editing" {
            try await PublishingTest.run(inputs[1])
            try await RecordingTest.run(scratch: inputs[3])
            try await PodcastTest.run(scratch: inputs[3])
        }
        if part == "recording" { return }
        let resources = inputs[0]
        let proofreader = try VietnameseProofreader(dictionary: resources.appendingPathComponent("vi.dic"))
        try checkTimelineAndProofreading(proofreader)
        print("PASS  Ngưỡng cắt, đệm lời thoại, đổi mốc phụ đề và rà dấu")
        try await verifyEditingAndMusic(scratch: inputs[3], resources: resources)

        let source = try await SourceVideo(url: inputs[1])
        let progress = SpeechProgress()
        let result = try await Analyzer.run(source, resources: resources, speechReady: { speech in
            await progress.receive(speech)
        }) { print("      \($0)") }
        let detected = await progress.reported
        try require(detected == result.speech && !result.speech.isEmpty,
                    "Phát hiện lời thoại cần được báo riêng trong lúc tìm phụ đề.")
        let expected = Array(repeating: ["hôm", "nay", "trời", "đẹp", "tôi", "đang", "lập", "kế", "hoạch"], count: 2)
            .flatMap { $0 }
        let actual = result.captions.map { $0.text.lowercased() }
        try require(actual == expected, "Cần đúng 18/18 từ và dấu trên clip có lời thoại biết trước. Nhận được: \(actual.joined(separator: " "))")
        print("PASS  Nhận đúng \(actual.count)/\(expected.count) từ và dấu từ âm thanh")

        for span in result.speech {
            let nearest = result.captions.map { abs($0.span.start - span.start) }.min() ?? 9
            try require(nearest <= 0.2, "Chữ đầu câu lệch tiếng \(seconds(nearest)) giây ở \(seconds(span.start)).")
        }
        var rough = result.captions
        for index in rough.indices {
            rough[index].span.start = max(0, rough[index].span.start - 0.7)
            rough[index].span.end = max(0.05, rough[index].span.end - 0.7)
        }
        rough[4].text = "Mình"  // A word that was corrected by hand.
        let timed = Analyzer.retime(rough, from: result.captions) ?? []
        try require(timed.map(\.id) == rough.map(\.id) && timed[4].text == "Mình"
                    && zip(timed, result.captions).enumerated().allSatisfy { index, pair in
                        abs(pair.0.span.start - pair.1.span.start) < (index == 4 ? 0.8 : 0.001) },
                    "Khớp lại giờ của phụ đề cũ bị sai.")
        try require(Analyzer.retime([Caption(text: "khác", span: Span(start: 0, end: 1))], from: result.captions) == nil,
                    "Không được khớp phụ đề của âm thanh khác.")
        print("PASS  Chữ đầu câu hiện đúng lúc với tiếng, phụ đề cũ được khớp lại và giữ chữ đã sửa")

        let timeline = CutTimeline(source: source.bounds, speech: result.speech, minimumPause: 0.65)
        try require(timeline.cutCount == 1 && timeline.shortenedBy >= 1.8,
                    "Cắt khoảng có tiếng nền nhưng không thoại: \(timeline.cutCount) khoảng, \(timeline.shortenedBy) giây.")
        try require(timeline.captionsAt30FPS(result.captions).count == expected.count,
                    "Sau khi cắt cần còn đủ 18 từ.")
        print("PASS  Bỏ \(seconds(timeline.shortenedBy)) giây tiếng nền, giữ đủ lời thoại")

        let scratch = inputs[3]
        for size in OutputSize.allCases where size != .original {
            let video = try VideoEdit(source: source, timeline: timeline, captions: result.captions, size: size,
                                      framing: size == .fullHD ? .fit : .fill)
            let file = scratch.appendingPathComponent(size.rawValue + ".mp4")
            try await video.export(to: file) { _ in }
            try await verifyMP4(file, size: size, duration: timeline.duration, audio: true)
            if size == .hd {
                try await verifyCaptionPixels(file, source: source, timeline: timeline, captions: result.captions,
                                              scratch: scratch)
            }
            print("PASS  H.264/AAC, 30 fps, \(size.label), \(size.ratio)")
        }

        let silent = try await SourceVideo(url: inputs[2])
        let silentAnalysis = try await Analyzer.run(silent, resources: resources) { _ in }
        let unchanged = CutTimeline(source: silent.bounds, speech: silentAnalysis.speech, minimumPause: 0.65)
        try require(silentAnalysis.captions.isEmpty && unchanged.cutCount == 0, "Video không có tiếng cần giữ nguyên.")
        let mutedExport = scratch.appendingPathComponent("no-audio.mp4")
        let muted = try VideoEdit(source: silent, timeline: unchanged, captions: [], size: .hd, framing: .fill)
        try await muted.export(to: mutedExport) { _ in }
        try await verifyMP4(mutedExport, size: .hd, duration: unchanged.duration, audio: false)
        try await verifyOrientation(source: silent, export: mutedExport)
        print("PASS  Video không có rãnh tiếng, giữ đúng chiều xoay trong metadata")
        try await verifyFilters(source: silent, timeline: unchanged, scratch: scratch)
        try await verifyBatchExport(source: silent, timeline: unchanged, scratch: scratch)

        if inputs.count == 6 { try await verifySample(inputs[4], export: inputs[5], resources: resources) }
    }

    private static func verifyEditingAndMusic(scratch: URL, resources: URL) async throws {
        let video = try await SourceVideo(url: scratch.appendingPathComponent("source-tone.mp4"))
        let initial = CutTimeline(source: video.bounds, speech: [], minimumPause: nil)
        try require(initial.splitPoint(at: 0) == nil && initial.splitPoint(at: 1) == 1,
                    "Chia đúng tại vạch phát và tránh mảnh rỗng ở đầu clip.")
        var changes = VideoEdits(splits: [1, 2])
        let split = initial.applying(changes)
        try require(split.kept.count == 3 && split.duration == initial.duration
                    && split.continuousRanges == initial.kept,
                    "Chia phải tạo ba clip liên tiếp mà vẫn giữ nguyên nội dung.")
        let crossing = Caption(text: "nối", span: Span(start: 0.88, end: 1.10))
        try require(split.captionsAt30FPS([crossing]).count == 1, "Chia clip không nhân đôi phụ đề qua vạch.")
        var blank = crossing
        blank.text = ""
        try require(split.captionPositions([blank])[blank.id] == crossing.span.start,
                    "Dòng phụ đề vẫn hiện khi người dùng tạm xóa chữ để gõ lại.")
        changes.deletions = [split.kept[1]]
        let cut = initial.applying(changes)
        let after = Caption(text: "sau", span: Span(start: 2.2, end: 2.5))
        try require(cut.kept.count == 2 && abs(cut.duration - 2) < 0.001
                    && abs((cut.remap([after]).first?.span.start ?? 0) - 1.2) < 0.001,
                    "Xóa clip giữa phải dồn video và phụ đề bên phải về đúng mốc.")
        let dialogue = [
            Caption(text: "Xin", span: Span(start: 0.10, end: 0.34)),
            Caption(text: "chào", span: Span(start: 0.36, end: 0.63)),
            Caption(text: "Hẹn", span: Span(start: 1.25, end: 1.45)),
            Caption(text: "gặp", span: Span(start: 1.47, end: 1.72))
        ]
        let chosen = Set(dialogue.prefix(2).map(\.id))
        let cuts = initial.deletionSpans(for: chosen, in: dialogue)
        try require(cuts == [Span(start: 0.10, end: 0.63)], "Xóa nhiều từ liền nhau phải bỏ cả khoảng ngắn giữa các từ.")
        let lineEdit = initial.applying(VideoEdits(deletions: cuts))
        let displayed = lineEdit.captionPositions(dialogue)
        try require(displayed.count == 2 && abs((displayed[dialogue[2].id] ?? 0) - 0.72) < 0.001
                    && abs(lineEdit.duration - (initial.duration - 0.53)) < 0.001,
                    "Xóa các dòng đã chọn phải bỏ đúng hình và tiếng, dồn mốc cho dòng sau.")
        let separate = Set([dialogue[0].id, dialogue[2].id])
        try require(initial.deletionSpans(for: separate, in: dialogue).count == 2,
                    "Bộ lọc phụ đề không được khiến các từ không chọn bị cắt cùng lúc.")

        changes.deletions = [video.bounds]
        try require(initial.applying(changes).duration == 0 && initial.duration > 0,
                    "Xóa clip cuối tạo timeline trống và giữ được bản gốc cho hoàn tác.")

        let wave = scratch.appendingPathComponent("test-music.wav")
        var pcm = Data(capacity: SpeechWave.bytesPerSecond * 3)
        for sample in 0..<(SpeechWave.sampleRate * 3) {
            let phase = 2 * Double.pi * 1_200 * Double(sample) / Double(SpeechWave.sampleRate)
            var value = Int16(sin(phase) * 12_000).littleEndian
            withUnsafeBytes(of: &value) { pcm.append(contentsOf: $0) }
        }
        var waveData = SpeechWave.header(byteCount: pcm.count)
        waveData.append(pcm)
        try waveData.write(to: wave)
        let song = LibrarySong(title: "Tone", artist: "", style: "", source: nil, license: nil, url: wave)
        let music = try await MusicSource(song: song, preserveForEditing: true)
        let looped = MusicClip.fill(music, duration: 7.2)
        try require(looped.count == 3 && looped.first?.start == 0
                    && abs((looped.last?.end ?? 0) - 7.2) < 0.001
                    && looped.allSatisfy { $0.volume == 0.20 }
                    && zip(looped, looped.dropFirst()).allSatisfy { $0.end == $1.start },
                    "Chèn nhạc cần lặp liền mạch từ 0 ở mức 20% và cắt phần cuối vừa video.")
        print("PASS  Nhạc lặp liền mạch từ giây 0 đến hết video, âm lượng mặc định 20%")
        var clip = MusicClip(music: music, start: 0.75, length: 1.25)
        clip.volume = 0.25
        let quiet = MusicClip(music: music, start: 0.17, length: 0.29, volume: 0.09)
        guard let moved = clip.moved(near: 1, in: cut.duration, on: [quiet, clip]) else {
            throw CutError.message("Không di chuyển được đoạn nhạc.")
        }
        try require(moved.id == clip.id && moved.start == 1 && moved.length == clip.length && moved.volume == clip.volume,
                    "Kéo nhạc phải đổi mốc phát mà vẫn giữ đoạn nhạc và âm lượng.")
        let blocker = MusicClip(music: music, start: 0.55, length: 0.45)
        let around = quiet.moved(near: 0.80, in: cut.duration, on: [quiet, blocker])
        try require(around.map { $0.start >= blocker.end || $0.end <= blocker.start } == true,
                    "Kéo nhạc không được chồng lên một đoạn khác.")
        let settings = PresetSettings(size: .portrait, framing: .fit, captionStyle: .yellow, captionsApplied: true,
                                      filter: .sunset, minimumPause: 0.45, pauseThreshold: 0.45)
        let preset = CutPreset(name: "Shorts", settings: settings, music: PresetMusic(looped, duration: 7.2))
        let saved = try JSONDecoder().decode(CutPreset.self, from: JSONEncoder().encode(preset))
        let clips = try await saved.music.loadClips(duration: 12.5)
        try require(saved.name == "Shorts" && saved.settings.size == .portrait && saved.settings.framing == .fit
                    && saved.settings.captionsApplied && saved.settings.captionStyle == .yellow
                    && saved.settings.filter == .sunset && saved.settings.pauseThreshold == 0.45
                    && clips.count == 5 && abs((clips.last?.end ?? 0) - 12.5) < 0.001,
                    "Presets should restore the saved settings and loop music to the new duration.")
        let fixed = try await PresetMusic([moved, quiet], duration: cut.duration).loadClips(duration: 5)
        try require(fixed.map(\.start) == [quiet.start, moved.start] && fixed.map(\.volume) == [quiet.volume, moved.volume],
                    "Presets should preserve custom music positions and volume.")
        print("PASS  Named presets restore settings, repeat music and preserve custom placements")
        try FileManager.default.removeItem(at: wave)
        let edit = try VideoEdit(source: video, timeline: cut, captions: [after], size: .hd, framing: .fill,
                                 music: [moved, quiet])
        let output = scratch.appendingPathComponent("editing-music-test.mp4")
        try await edit.export(to: output) { _ in }
        try await verifyMP4(output, size: .hd, duration: cut.duration, audio: true)
        let mixedSound = scratch.appendingPathComponent("mixed-sound.wav")
        let outputMedia = try await SourceVideo(url: output)
        try outputMedia.makeWave(at: mixedSound)
        let data = try Data(contentsOf: mixedSound)
        let quietMusic = tone(1_200, in: data, from: 0.23, to: 0.40)
        let oldPosition = tone(1_200, in: data, from: 0.79, to: 0.97)
        let movedMusic = tone(1_200, in: data, from: 1.15, to: 1.5)
        let original = tone(440, in: data, from: 1.15, to: 1.5)
        try require(quietMusic > 0.012 && movedMusic > quietMusic * 1.8 && oldPosition < 0.01 && original > 0.055,
                    "MP4 phải giữ âm gốc, đổi mốc nhạc và áp đúng âm lượng từng đoạn. Âm đo được \(quietMusic), \(oldPosition), \(movedMusic), \(original).")
        print("PASS  Xóa dòng phụ đề cắt video đúng đoạn, di chuyển nhạc và chỉnh âm lượng riêng")
        print("PASS  Chia và xóa clip, đồng bộ phụ đề, nhạc vào đúng mốc và trộn cùng âm gốc")
        print("PASS  Xuất được nhạc đã chèn sau khi tệp thư viện bị xóa")
        let archive = try MusicLibrary.archive(in: resources)
        try require(archive.count == 42 && archive.allSatisfy {
            $0.license == "CC0 1.0" && $0.download?.url.host == "archive.org" && $0.download!.bytes > 0
        }, "Danh mục online phải có đủ tệp CC0 đã đối chiếu của Internet Archive.")
        try require(Set(archive.map(\.style)).count > 4, "Danh mục cần chia theo chỉ mục.")
        try require(SubtitleStyle.allCases.count == 5
                    && SubtitleStyle.pop.animation(elapsed: 0.05, duration: 0.5, width: 720).scale > 1
                    && SubtitleStyle.slide.animation(elapsed: 0, duration: 0.5, width: 720).y < 0,
                    "Cần đủ năm kiểu phụ đề và hai hiệu ứng chuyển động.")
        print("PASS  Danh mục Archive theo nhóm và năm kiểu phụ đề")
    }

    private static func tone(_ frequency: Double, in data: Data, from start: Double, to end: Double) -> Double {
        let rate = Double(SpeechWave.sampleRate)
        let first = Int(start * rate)
        let last = min(Int(end * rate), (data.count - 44) / 2)
        guard last > first else { return 0 }
        return data.withUnsafeBytes { buffer in
            var real = 0.0
            var imaginary = 0.0
            for index in first..<last {
                let raw = buffer.loadUnaligned(fromByteOffset: 44 + index * 2, as: Int16.self)
                let value = Double(Int16(littleEndian: raw)) / 32_768
                let phase = 2 * Double.pi * frequency * Double(index) / rate
                real += value * cos(phase)
                imaginary += value * sin(phase)
            }
            return hypot(real, imaginary) * 2 / Double(last - first)
        }
    }

    private static func checkTimelineAndProofreading(_ proofreader: VietnameseProofreader) throws {
        let bounds = Span(start: 0, end: 12)
        let speech = [Span(start: 1, end: 3), Span(start: 3.4, end: 6), Span(start: 9, end: 11)]
        let cut = CutTimeline(source: bounds, speech: speech, minimumPause: 0.65)
        try require(cut.kept.count == 2 && cut.cutCount == 3, "Cắt đầu, giữa và cuối, giữ khoảng ngắn.")
        try require(abs(cut.duration - 7.72) < 0.0001, "Giữ đệm 180 ms ở ranh giới.")
        let captions = [
            Caption(text: "lập", span: Span(start: 2, end: 2.4)),
            Caption(text: "kế hoạch", span: Span(start: 9.5, end: 10.2))
        ]
        let shifted = cut.captionsAt30FPS(captions)
        let spans = zip(shifted, shifted.dropFirst())
        try require(shifted.map(\.text) == ["lập", "kế", "hoạch"]
                    && abs(shifted[1].span.start - 6.04) <= 1.0 / 30
                    && spans.allSatisfy { $0.span.end <= $1.span.start },
                    "Mốc phụ đề theo video đã cắt, một từ mỗi khung hình.")
        let retained = CutTimeline(source: bounds, speech: [], minimumPause: 0.65)
        let disabled = CutTimeline(source: bounds, speech: speech, minimumPause: nil)
        try require(retained.duration == 12 && disabled.duration == 12, "Giữ nguồn khi tắt cắt hoặc không có lời.")

        let span = Span(start: 0, end: 0.4)
        let normalized = proofreader.review(Caption(text: "tie\u{0302}\u{0301}ng", span: span))
        let suggested = proofreader.review(Caption(text: "kêz", span: span))
        let correct = proofreader.review(Caption(text: "nghĩ", span: span))
        let corrected = proofreader.review(Caption(text: "hóan", span: span))
        let rechecked = Analyzer.reconcile([correct], with: [Caption(text: "nghỉ", span: span)])
        try require(Array(normalized.text.utf8) == Array("tiếng".utf8) && !normalized.needsReview,
                    "Chuẩn hoá Unicode NFC giữ dấu.")
        try require(suggested.needsReview && !correct.needsReview && corrected.text == "hoán",
                    "Giữ từ đúng, sửa vị trí dấu chắc chắn, đánh dấu từ lạ.")
        try require(rechecked.first?.needsReview == true && rechecked.first?.suggestions.contains("nghỉ") == true,
                    "Đánh dấu khi hai lượt nghe khác dấu.")
        let sentences = "tham dự khoa học về khoa học hoàn thành mục tiêu cột móc".split(separator: " ")
        let timed = sentences.enumerated().map { index, word in
            Caption(text: String(word), span: Span(start: Double(index) * 0.3, end: Double(index + 1) * 0.3))
        }
        let context = proofreader.reviewPhrases(timed).map(\.text).joined(separator: " ")
        try require(context == "tham dự khóa học về khoa học hoàn thành mục tiêu cột mốc",
                    "Rà từ đồng âm theo cụm, giữ cụm hợp ngữ cảnh. Nhận được: \(context)")
        let anchor = ["hẹn", "gặp", "lại", "anh"].enumerated().map { index, word in
            Caption(text: word, span: Span(start: 8.6 + Double(index) * 0.18, end: 8.78 + Double(index) * 0.18))
        }
        let unconfirmed = (0..<9).map { index in
            Caption(text: "dư", span: Span(start: 9.4 + Double(index) * 0.015, end: 9.41 + Double(index) * 0.015))
        }
        let ending = Analyzer.confirmEnding(anchor + unconfirmed, against: anchor, end: 10)
        try require(ending.map(\.text) == anchor.map(\.text), "Bỏ cụm dồn sai mốc khi lượt nghe riêng xác nhận câu chốt.")
    }

    private static func verifySample(_ input: URL, export: URL, resources: URL) async throws {
        let source = try await SourceVideo(url: input)
        let result = try await Analyzer.run(source, resources: resources) { print("      \($0)") }
        let timeline = CutTimeline(source: source.bounds, speech: result.speech, minimumPause: 0.45)
        let rendered = timeline.captionsAt30FPS(result.captions)
        let words = rendered.map(\.text)
        let tail = words.suffix(14).joined(separator: " ")
        try require(words.count > 250 && result.speech.count > 6 && rendered.last!.span.end > timeline.duration * 0.90,
                    "Phải có lời tiếng Việt đầu, giữa, cuối video thật. Cuối video: \(tail)")
        // This independent spot-check is applied after analysis. It never feeds
        // expected words into the model or the edit.
        let beginning = Array(words.prefix(20)).joined(separator: " ").lowercased()
        try require(beginning.hasPrefix("một trong lý do mà chúng ta khó thành công"),
                    "Kiểm tra lời mở đầu video thật. Nhận được: \(beginning)")
        try require(tail.lowercased().hasSuffix("xin chào và hẹn gặp lại các bạn"),
                    "Kiểm tra câu chốt từ lượt nghe riêng đoạn cuối. Nhận được: \(tail)")
        try require(timeline.cutCount > 0 && timeline.shortenedBy > 0.25, "Phải cắt khoảng dừng trên video thật.")
        let output = try VideoEdit(source: source, timeline: timeline, captions: result.captions,
                                   size: .fullHD, framing: .fill)
        try await output.export(to: export) { _ in }
        try await verifyMP4(export, size: .fullHD, duration: timeline.duration, audio: true)
        print("PASS  Video thật: \(words.count) từ, \(result.captions.filter(\.needsReview).count) cần rà, \(timeline.cutCount) khoảng cắt")
        print("      \(seconds(source.bounds.duration)) → \(seconds(timeline.duration)) giây")
        print("      Mở đầu: \(beginning)")
        print("      Cuối: \(tail)")
        print("      MP4: \(export.path)")
    }

    private static func verifyMP4(_ url: URL, size: OutputSize, duration: Double, audio: Bool) async throws {
        let output = try await SourceVideo(url: url)
        let rate = try await output.video.load(.nominalFrameRate)
        let videoCodec = try await output.video.load(.formatDescriptions).first.map(CMFormatDescriptionGetMediaSubType)
        let audioCodec = try await output.audio?.load(.formatDescriptions).first.map(CMFormatDescriptionGetMediaSubType)
        try require(output.size == size.dimensions && abs(rate - 30) < 0.2 && videoCodec == kCMVideoCodecType_H264,
                    "MP4 cần đúng kích thước, H.264 và 30 fps. Nhận được \(output.size), \(rate) fps, codec \(String(describing: videoCodec)).")
        try require(audio ? audioCodec == kAudioFormatMPEG4AAC : output.audio == nil, "Rãnh tiếng MP4 cần đúng.")
        try require(abs(output.bounds.duration - duration) < 0.08,
                    "Thời lượng file xuất sai: \(output.bounds.duration), dự kiến \(duration).")
    }

    private static func verifyBatchExport(source: SourceVideo, timeline: CutTimeline, scratch: URL) async throws {
        let folder = scratch.appendingPathComponent("batch", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let name = source.url.deletingPathExtension().lastPathComponent
        let existing = folder.appendingPathComponent("\(name)-Cut-720x1280.mp4")
        let previous = Data("previous export".utf8)
        try previous.write(to: existing)
        let tags = ["Cut Test", "Shorts"]
        let jobs = VideoExportJob.plan(sizes: [.hd, .square], name: name + "-Cut", folder: folder, tags: tags)
        try require(jobs.first?.url.lastPathComponent == "\(name)-Cut-720x1280 (2).mp4"
                    && jobs.last?.url.lastPathComponent == "\(name)-Cut-1080x1080.mp4",
                    "Batch export should include each size in the filename and avoid existing files.")
        for job in jobs {
            let edit = try VideoEdit(source: source, timeline: timeline, captions: [], size: job.size, framing: .fit)
            try await edit.export(to: job.url, replaceExisting: false) { _ in }
            try job.saveFinderTags()
            let saved = try job.url.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
            try require(Set(saved) == Set(tags), "Each exported video should retain the selected Finder tags.")
            try await verifyMP4(job.url, size: job.size, duration: timeline.duration, audio: false)
        }
        let edit = try VideoEdit(source: source, timeline: timeline, captions: [], size: .hd, framing: .fit)
        do {
            try await edit.export(to: existing, replaceExisting: false) { _ in }
            throw CutError.message("Batch export overwrote an existing file.")
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST) {}
        let unchanged = try Data(contentsOf: existing)
        try require(unchanged == previous, "Existing export should remain untouched.")
        print("PASS  Multiple MP4 sizes keep their chosen names and Finder tags without overwriting")
    }

    private static func verifyCaptionPixels(_ burned: URL, source: SourceVideo, timeline: CutTimeline,
                                            captions: [Caption], scratch: URL) async throws {
        let uncaptioned = try VideoEdit(source: source, timeline: timeline, captions: [], size: .hd, framing: .fill)
        let cleanURL = scratch.appendingPathComponent("without-captions.mp4")
        try await uncaptioned.export(to: cleanURL) { _ in }
        let expected = Array(timeline.captionsAt30FPS(captions).prefix(2))
        try require(expected.count == 2 && expected[0].text != expected[1].text, "Cần hai từ khác nhau để kiểm tra khung hình.")
        let a = AVAssetImageGenerator(asset: AVURLAsset(url: burned))
        let b = AVAssetImageGenerator(asset: AVURLAsset(url: cleanURL))
        for generator in [a, b] {
            generator.requestedTimeToleranceAfter = .zero
            generator.requestedTimeToleranceBefore = .zero
        }
        var fingerprints: [Int] = []
        for (index, word) in expected.enumerated() {
            let time = CMTime(seconds: (word.span.start + word.span.end) / 2, preferredTimescale: 600)
            let frame = try await a.image(at: time).image
            let cleanFrame = try await b.image(at: time).image
            let withText = try countPixels(frame)
            let withoutText = try countPixels(cleanFrame)
            try require(withText.white > 140 && withText.black > 60
                        && withText.blackCoverage < 0.55
                        && withoutText.white < 50 && withoutText.black < 50,
                        "Cần chữ trắng viền đen và phần nền video hiện quanh chữ. \(withText) / \(withoutText)")
            fingerprints.append(withText.white)
            let imageURL = scratch.appendingPathComponent("word-\(index).png")
            if let writer = CGImageDestinationCreateWithURL(imageURL as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(writer, frame, nil)
                _ = CGImageDestinationFinalize(writer)
            }
        }
        try require(abs(fingerprints[0] - fingerprints[1]) > 20, "Từ xuất hiện phải thay đổi theo thời gian.")
        print("PASS  Hai khung MP4 có chữ trắng viền đen, giữ nền video quanh từng từ")
    }

    private static func verifyOrientation(source: SourceVideo, export: URL) async throws {
        let reference = AVAssetImageGenerator(asset: source.asset)
        reference.appliesPreferredTrackTransform = true
        let expected = try await reference.image(at: .zero).image
        let actual = try await AVAssetImageGenerator(asset: AVURLAsset(url: export)).image(at: .zero).image
        try require(expected.width < expected.height, "Tệp kiểm thử phải có chiều xoay dọc.")
        let expectedTop = try redOrBlue(expected, heightRatio: 0.25)
        let expectedBottom = try redOrBlue(expected, heightRatio: 0.75)
        let actualTop = try redOrBlue(actual, heightRatio: 0.25)
        let actualBottom = try redOrBlue(actual, heightRatio: 0.75)
        try require(expectedTop != expectedBottom && expectedTop == actualTop && expectedBottom == actualBottom,
                    "Video xuất phải có đúng chiều xoay so với video gốc.")
    }

    private static func redOrBlue(_ image: CGImage, heightRatio: Double) throws -> Bool {
        let rgb = try pixelRGB(image, x: image.width / 2, y: Int(Double(image.height) * heightRatio))
        return rgb[0] > rgb[2]
    }

    private static func verifyFilters(source: SourceVideo, timeline: CutTimeline, scratch: URL) async throws {
        var previewResults: [[Int]] = []
        var exportResults: [[Int]] = []
        for filter in VideoFilter.allCases {
            let edit = try VideoEdit(source: source, timeline: timeline, captions: [], size: .square,
                                     framing: .fit, filter: filter)
            let preview = AVAssetImageGenerator(asset: edit.asset)
            preview.videoComposition = edit.video
            let previewFrame = try await preview.image(at: .zero).image
            let file = scratch.appendingPathComponent("filter-\(filter.rawValue).mp4")
            try await edit.export(to: file) { _ in }
            let exportFrame = try await AVAssetImageGenerator(asset: AVURLAsset(url: file)).image(at: .zero).image

            var previewColors: [Int] = []
            var exportColors: [Int] = []
            for y in [exportFrame.height / 4, exportFrame.height * 3 / 4] {
                let expected = try pixelRGB(previewFrame, x: previewFrame.width / 2, y: y)
                let pixel = try pixelRGB(exportFrame, x: exportFrame.width / 2, y: y)
                // The encoded YCbCr video and the preview pixel buffer need not round to the same RGB channels.
                try require(zip(expected, pixel).allSatisfy { abs($0.0 - $0.1) < 42 },
                            "Bộ lọc \(filter.label) cần cùng màu khi xem trước và khi xuất. \(expected) / \(pixel)")
                if filter == .monochrome {
                    try require(abs(pixel[0] - pixel[1]) < 6 && abs(pixel[1] - pixel[2]) < 6,
                                "Bộ lọc trắng đen cần cho điểm ảnh xám. \(pixel)")
                }
                previewColors.append(contentsOf: expected)
                exportColors.append(contentsOf: pixel)
            }
            let margin = try pixelRGB(exportFrame, x: 10, y: exportFrame.height / 2)
            try require(margin.allSatisfy { $0 < 8 }, "Bộ lọc \(filter.label) cần giữ mép đen.")
            for (previousColors, colors) in [(previewResults, previewColors), (exportResults, exportColors)] {
                try require(previousColors.allSatisfy { previous in
                    zip(previous, colors).reduce(0) { $0 + abs($1.0 - $1.1) } > 15
                }, "Bộ lọc \(filter.label) cần khác màu gốc và các bộ lọc khác. \(colors)")
            }
            previewResults.append(previewColors)
            exportResults.append(exportColors)
        }
        print("PASS  Bốn bộ lọc có màu khác nhau, khớp giữa khung xem trước và MP4")
    }

    private static func pixelRGB(_ image: CGImage, x: Int, y: Int) throws -> [Int] {
        guard let area = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { throw CutError.message("Không đọc được chiều xoay từ pixel.") }
        context.draw(area, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixel = data.assumingMemoryBound(to: UInt8.self)
        return [Int(pixel[0]), Int(pixel[1]), Int(pixel[2])]
    }

    private static func countPixels(_ image: CGImage) throws -> (black: Int, white: Int, blackCoverage: Double) {
        let width = image.width
        let height = image.height
        let y = Int(Double(height) * 0.68)
        let crop = CGRect(x: width / 6, y: y, width: width * 2 / 3, height: Int(Double(height) * 0.12))
        guard let area = image.cropping(to: crop),
              let context = CGContext(data: nil, width: area.width, height: area.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { throw CutError.message("Không kiểm tra được pixel khung hình.") }
        context.draw(area, in: CGRect(x: 0, y: 0, width: area.width, height: area.height))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var black = 0
        var white = 0
        var textBounds = CGRect.null
        for row in 0..<area.height {
            for col in 0..<area.width {
                let i = row * context.bytesPerRow + col * 4
                let isBlack = max(pixels[i], pixels[i + 1], pixels[i + 2]) < 30
                let isWhite = min(pixels[i], pixels[i + 1], pixels[i + 2]) > 225
                if isBlack { black += 1 }
                if isWhite { white += 1 }
                if isBlack || isWhite {
                    textBounds = textBounds.union(CGRect(x: col, y: row, width: 1, height: 1))
                }
            }
        }
        let coverage = textBounds.isNull ? 0 : Double(black) / (textBounds.width * textBounds.height)
        return (black, white, coverage)
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw CutError.message(message) }
    }

    private static func seconds(_ duration: Double) -> String { String(format: "%.2f", duration) }
}
