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
            try await PodcastTest.run(resources: inputs[0], scratch: inputs[3])
        }
        if part == "recording" { return }
        let resources = inputs[0]
        let proofreader = try VietnameseProofreader(dictionary: resources.appendingPathComponent("vi.dic"))
        try checkTimelineAndProofreading(proofreader)
        try checkTimelineLookups()
        try checkRemovedPausesMessage()
        print("PASS  Ngưỡng cắt, đệm lời thoại, đổi mốc phụ đề và rà dấu")
        try await verifyEditingAndMusic(scratch: inputs[3], fixture: inputs[1], resources: resources)
        try await verifyCombinedClips(scratch: inputs[3])
        try await checkShortcutsAndRecordingArea()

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
        try await verifyMeetingExport(scratch: scratch)

        if inputs.count == 6 { try await verifySample(inputs[4], export: inputs[5], resources: resources) }
    }

    private static func verifyEditingAndMusic(scratch: URL, fixture: URL, resources: URL) async throws {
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
        let mixed = (0..<400).map { index in
            let start = Double(index * 37 % 400) / 100
            return Caption(text: "từ", span: Span(start: start, end: start + (index % 50 == 0 ? 1.5 : 0.02)))
        }
        for clip in split.kept {
            let found = CaptionIndex(mixed).words(in: clip).filter { $0.span.intersection(clip) != nil }.map(\.id)
            try require(Set(found) == Set(mixed.filter { $0.span.intersection(clip) != nil }.map(\.id)) && !found.isEmpty,
                        "Tìm nhanh phải thấy đủ mọi từ trong clip, kể cả từ dài chồng lên từ ngắn.")
        }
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
        try await verifyEditorChanges(video: video.url, song: song, preset: preset, fixture: fixture, resources: resources)
        try await verifyMusicLibrary(in: scratch, wave: wave)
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
        try require(SubtitleStyle.allCases.count == 6 && SubtitleStyle.sentence.label == "Sentence"
                    && SubtitleStyle.pop.animation(elapsed: 0.05, duration: 0.5, width: 720).scale > 1
                    && SubtitleStyle.slide.animation(elapsed: 0, duration: 0.5, width: 720).y < 0,
                    "Cần đủ sáu kiểu phụ đề và hai hiệu ứng chuyển động theo từ.")
        print("PASS  Sáu kiểu phụ đề và hai hiệu ứng chuyển động theo từ")
    }

    private static func verifyMusicLibrary(in scratch: URL, wave: URL) async throws {
        let files = FileManager.default
        let library = scratch.appendingPathComponent("Music", isDirectory: true)
        let archive = library.appendingPathComponent("Archive", isDirectory: true)
        let youtube = library.appendingPathComponent("YouTube", isDirectory: true)
        try files.createDirectory(at: archive, withIntermediateDirectories: true)
        try files.createDirectory(at: youtube, withIntermediateDirectories: true)
        let archived = archive.appendingPathComponent("archived.wav")
        let previousImport = youtube.appendingPathComponent("previous-import.wav")
        try files.copyItem(at: wave, to: archived)
        try files.copyItem(at: wave, to: previousImport)

        let oldJSON = try JSONSerialization.data(withJSONObject: [
            "title": "Bản lưu cũ", "artist": "", "style": "", "url": archived.absoluteString,
            "source": "https://example.com/credits", "license": "CC0 1.0",
            "download": ["url": "https://example.com/archived.wav", "bytes": 1]
        ])
        let oldSong = try JSONDecoder().decode(LibrarySong.self, from: oldJSON)
        try require(oldSong.title == "Bản lưu cũ" && oldSong.url == archived && oldSong.license == "CC0 1.0",
                    "Dữ liệu bài nhạc cũ có trường download phải đọc được và giữ đường dẫn trên máy.")
        let clips = try await PresetMusic.loop(song: oldSong, volume: 0.2).loadClips(duration: 2)
        try require(clips.count == 1 && clips.first?.length == 2,
                    "Preset cũ phải dùng được bản nhạc còn trên đĩa.")

        for name in ["first.wav", "second.wav", "third.wav"] {
            let input = scratch.appendingPathComponent(name)
            try files.copyItem(at: wave, to: input)
            _ = try await MusicLibrary.importFile(input, into: library)
        }
        let songs = try MusicLibrary.imported(in: library)
        try require(songs.map { $0.url.lastPathComponent } == ["first.wav", "previous-import.wav", "second.wav", "third.wav"]
                    && files.fileExists(atPath: archived.path),
                    "Thư viện chỉ hiện các tệp đã nhập, kể cả trong YouTube, và giữ nguyên tệp trong Archive.")
        print("PASS  Đọc nhạc trong preset cũ, nhập nhiều tệp và giữ nguyên thư mục Archive")
    }

    @MainActor
    private static func verifyEditorChanges(video: URL, song: LibrarySong, preset: CutPreset,
                                            fixture: URL, resources: URL) async throws {
        let editor = EditorModel()
        func settle() async throws {
            for _ in 0..<600 where editor.busy { try await Task.sleep(for: .milliseconds(50)) }
            try require(!editor.busy && editor.error == nil, editor.error ?? "Cut bận quá lâu.")
        }
        editor.open(video, size: .hd, autoCaptions: false)
        try await settle()
        for point in [0.6, 1.2, 1.8] {
            editor.seek(to: point)
            editor.split()
        }
        guard let clips = editor.timeline?.clips, clips.count == 4 else { throw CutError.message("Cần bốn đoạn video.") }
        editor.moveVideo(clips[3].segment, near: 0)
        editor.moveVideo(clips[1].segment, near: 0)
        editor.select(.video(clips[3].segment))
        editor.deleteSelection()
        try require(editor.timeline?.clips.map(\.segment) == [clips[1], clips[0], clips[2]].map(\.segment),
                    "Xóa đoạn làm mốc phải giữ nguyên thứ tự các đoạn còn lại.")

        try await editor.addMusic(song, to: editor.projectID)
        editor.setVideoFilter(.sunset)
        editor.setContinuousEdit(.musicVolume, editing: true)
        editor.setSelectedMusicVolume(0.4)
        editor.setSelectedMusicVolume(0.6)
        editor.setContinuousEdit(.musicVolume, editing: false)
        editor.undo()
        try require(editor.musicClips.first?.volume == 0.2 && editor.videoFilter == .sunset,
                    "Hoàn tác một lần kéo phải trả lại âm lượng ban đầu và giữ bộ lọc.")
        editor.undo()
        try require(editor.videoFilter == .original, "Lần hoàn tác tiếp theo phải bỏ bộ lọc.")
        editor.redo()
        editor.redo()
        try require(editor.musicClips.first?.volume == 0.6, "Làm lại phải áp âm lượng cuối của lần kéo.")

        editor.open(fixture, autoCaptions: false)
        try await settle()
        defer { _ = editor.newProject() }
        let originalDuration = editor.duration
        try require(editor.canGenerateCaptions, "Video mới cần bắt đầu khi chưa dò lời thoại.")
        editor.applyPreset(preset, resources: resources)
        try await settle()
        try require(editor.duration < originalDuration - 1 && editor.timeline?.blocks.count == 1
                    && editor.timeline?.blocks.first?.isCombined == true
                    && abs((editor.musicClips.last?.end ?? 0) - editor.duration) < 0.001,
                    "Preset phải tự dò lời thoại, cắt khoảng nghỉ và lặp nhạc vừa thời lượng đã cắt.")
        editor.undo()
        try require(abs(editor.duration - originalDuration) < 0.001 && editor.musicClips.isEmpty,
                    "Một lần hoàn tác phải trả lại thời lượng và nhạc trước khi áp preset.")
        editor.open(fixture, autoCaptions: false)
        try await settle()
        editor.cutPauses(resources: resources)
        try require(editor.requestedPauseThreshold != nil, "Cần giữ yêu cầu cắt trong lúc đang dò lời thoại.")
        for _ in 0..<600 where editor.requestedPauseThreshold != nil { try await Task.sleep(for: .milliseconds(50)) }
        try require(editor.requestedPauseThreshold == nil && editor.timeline?.blocks.count == 1
                    && editor.timeline?.blocks.first?.isCombined == true && editor.duration < originalDuration - 1,
                    "Yêu cầu cắt đang chờ phải gom đoạn ngay khi có kết quả dò lời thoại.")
        guard let first = editor.automaticTimeline?.clips.first, let source = editor.source else {
            throw CutError.message("Thiếu đoạn lời thoại đầu tiên.")
        }
        editor.undo()
        try require(abs(editor.duration - originalDuration) < 0.001 && !editor.canSeparateClips,
                    "Một lần hoàn tác phải bỏ cả thao tác cắt đang chờ và thao tác gom.")
        editor.seek(to: first.source.start + first.source.duration / 2 - source.bounds.start)
        editor.split()
        guard let last = editor.timeline?.blocks.last, editor.timeline?.blocks.count == 2 else {
            throw CutError.message("Thiếu hai khối chỉnh tay trước khi cắt khoảng nghỉ.")
        }
        editor.moveVideo(last.segment, near: 0)
        editor.cutPauses()
        try require(editor.timeline?.blocks.count == 2 && editor.timeline?.blocks.first?.isCombined == true
                    && editor.timeline?.blocks.first?.segment.source.start == last.segment.source.start,
                    "Cắt lần đầu phải giữ hai khối đã chia và thứ tự đã kéo bằng tay.")
        print("PASS  Giữ thứ tự khi xóa đoạn, hoàn tác âm lượng, áp preset có cắt khoảng nghỉ")
    }

    @MainActor
    private static func verifyCombinedClips(scratch: URL) async throws {
        let file = scratch.appendingPathComponent("combine-source.mp4")
        let takeFile = scratch.appendingPathComponent("inserted-take.mp4")
        let store = ProjectStore(directory: scratch.appendingPathComponent("Dự án ghép clip"))
        let editor = EditorModel(projectStore: store)
        func settle(_ editor: EditorModel) async throws {
            for _ in 0..<600 where editor.busy { try await Task.sleep(for: .milliseconds(50)) }
            try require(!editor.busy && editor.error == nil, editor.error ?? "Dự án ghép clip xử lý quá lâu.")
        }
        editor.open(file, size: .original, autoCaptions: false)
        try await settle(editor)
        guard let id = try store.list().first?.id else { throw CutError.message("Thiếu dự án thử ghép clip.") }
        try require(editor.newProject(), "Cần lưu dự án mẫu trước khi mở bản lưu cũ.")
        let saved = try store.load(id)
        let speech = (0..<320).map { index in
            let time = 0.3 + Double(index) * 0.62
            return Span(start: time, end: time + 0.1)
        }
        let captions = speech.map { Caption(text: "chào", span: $0) }
        var settings = saved.settings
        settings.minimumPause = 0.45
        settings.pauseThreshold = 0.45
        try store.save(ProjectSnapshot(id: id, name: saved.name, primary: saved.primary,
            sourceDirectory: saved.sourceDirectory, video: VideoEdits(), placements: [], recordings: [], music: [],
            settings: settings, appliedPauseThreshold: 0.45, speech: speech, captions: captions, primaryCaptionReady: true,
            transcribedRecordings: [], originalRecording: false, timelineZoom: 1, playhead: 0,
            exportFolder: nil, captionsAligned: true))
        editor.openProject(id)
        try await settle(editor)
        guard let legacy = editor.timeline, let media = editor.source else { throw CutError.message("Thiếu video cũ.") }
        try require(legacy.blocks.count == 320 && editor.canCombineClips, "Bản lưu cũ phải mở với đủ 320 đoạn chưa gom.")
        let playerItem = editor.player.currentItem
        editor.combineClips()
        guard let combined = editor.timeline else { throw CutError.message("Thiếu kết quả ghép clip.") }
        try require(combined.blocks.count == 1 && combined.blocks[0].isCombined && editor.canSeparateClips
                    && combined.continuousClips == legacy.continuousClips && combined.duration == legacy.duration
                    && combined.captionPositions(captions) == legacy.captionPositions(captions)
                    && editor.player.currentItem === playerItem,
                    "Gom phải giữ nguyên đoạn nguồn, thời lượng, mốc phụ đề và trình phát.")
        var durations: [CMTime] = []
        for (index, timeline) in [legacy, combined].enumerated() {
            let output = scratch.appendingPathComponent("combine-\(index).mp4")
            let edit = try VideoEdit(source: media, timeline: timeline, captions: captions, size: .original, framing: .fit)
            try await edit.export(to: output) { _ in }
            durations.append(try await AVURLAsset(url: output).load(.duration))
        }
        try require(durations[0] == durations[1] && abs(durations[0].seconds - legacy.duration) <= 1.0 / 30,
                    "Hai tệp MP4 phải có cùng thời lượng trước và sau khi gom 320 đoạn.")
        editor.undo()
        try require(editor.timeline?.blocks.count == 320 && editor.player.currentItem === playerItem,
                    "Hoàn tác gom phải hiện lại 320 đoạn ngay trên trình phát cũ.")
        editor.redo()
        editor.separateClips()
        try require(editor.timeline?.blocks.count == 320, "Tách phải hiện đủ các đoạn bên trong.")
        editor.undo()
        try require(editor.timeline?.blocks.count == 1, "Hoàn tác Tách phải trả lại khối đã gom.")
        editor.redo()
        editor.combineClips()
        editor.seek(to: 0.2)
        editor.split()
        try require(editor.timeline?.blocks.count == 2 && editor.timeline?.blocks.last?.isCombined == true
                    && editor.timeline?.continuousClips == legacy.continuousClips,
                    "C phải chia được giữa một đoạn nguồn trong khối gom thủ công.")
        editor.undo()
        editor.undo()

        editor.cutPauses()
        try require(editor.timeline?.blocks.count == 1 && editor.timeline?.continuousClips == legacy.continuousClips,
                    "Trim Pauses cùng ngưỡng phải gom lại các đoạn do cắt tạo ra.")
        editor.undo()
        try require(editor.timeline?.blocks.count == 320, "Trim Pauses và gom phải dùng chung một bước hoàn tác.")
        editor.redo()
        let message = removedPausesMessage(legacy.shortenedBy)
        try require(editor.pauseCutMessage == message, "Dòng báo phải ghi đúng thời lượng đã cắt.")

        let a = legacy.clips[100], b = legacy.clips[220]
        editor.seek(to: a.start)
        editor.split()
        try require(editor.timeline?.blocks.count == 2 && editor.timeline?.continuousClips == legacy.continuousClips,
                    "C phải chia khối tại ranh giới giữa hai đoạn bên trong và giữ nguyên nội dung phát.")
        editor.seek(to: b.start)
        editor.split()
        guard let three = editor.timeline?.blocks, three.count == 3 else { throw CutError.message("Chia lần hai phải có ba khối.") }
        editor.select(.video(three[1].segment))
        editor.deleteSelection()
        try require(editor.timeline?.blocks.count == 2 && editor.timeline?.clips.count == 200,
                    "D phải xóa toàn bộ 120 đoạn của khối giữa.")
        editor.moveVideo(three[2].segment, near: 0)
        let moved = editor.timeline?.clips
        try require(editor.timeline?.blocks.first?.segment == three[2].segment, "Kéo phải đổi thứ tự cả khối.")
        editor.undo()
        try require(editor.timeline?.blocks.first?.segment == three[0].segment, "Hoàn tác kéo phải trả lại thứ tự.")
        editor.redo()
        try require(editor.timeline?.clips == moved, "Làm lại phải đổi thứ tự toàn bộ các đoạn trong khối.")

        editor.importRecording(RecordingResult(url: takeFile, size: nil), at: editor.recordingPlacement())
        try await settle(editor)
        guard let take = editor.stagedRecordings.first else { throw CutError.message("Thiếu bản ghi trên Track 2.") }
        editor.insertRecording(take.id, at: 0)
        try require(editor.timeline?.blocks.first?.recordingID == take.id, "Cần chèn được bản ghi trước khối.")
        editor.undo()
        editor.insertRecording(take.id, at: editor.duration)
        try require(editor.timeline?.blocks.last?.recordingID == take.id, "Cần chèn được bản ghi sau khối.")
        editor.undo()
        editor.insertRecording(take.id, at: 0.2)
        guard let withTake = editor.timeline, withTake.blocks.count == 4 else {
            throw CutError.message("Chèn bên trong phải tách khối thành hai bên bản ghi.")
        }
        try require(withTake.blocks[1].recordingID == take.id && editor.stagedRecordings.isEmpty,
                    "Bản ghi phải chuyển từ Track 2 vào đúng giữa khối.")

        editor.combineClips()
        try require(editor.timeline?.blocks.count == 1 && editor.timeline?.clips == withTake.clips,
                    "Gom lại phải bao gồm bản ghi và giữ thứ tự nguồn đã sửa.")
        editor.minimumPause = 0.65
        let deleted = Span(start: a.source.start, end: b.source.start)
        try require(editor.duration > withTake.duration && editor.timeline?.blocks.count == 4
                    && editor.timeline?.blocks[1].recordingID == take.id
                    && editor.timeline?.kept.allSatisfy { $0.intersection(deleted) == nil } == true,
                    "Tăng ngưỡng phải trả khoảng nghỉ, giữ thứ tự, chỗ chèn và phần đã xóa.")
        editor.undo()
        try require(editor.minimumPause == 0.45 && editor.timeline?.blocks.count == 1 && editor.timeline?.clips == withTake.clips,
                    "Một lần hoàn tác phải trả lại ngưỡng cũ và khối đã gom.")
        editor.redo()
        editor.minimumPause = 0.45
        try require(editor.timeline?.clips == withTake.clips && editor.timeline?.blocks.count == 4,
                    "Giảm ngưỡng phải cắt lại đúng các khoảng nghỉ và giữ mọi ranh giới chỉnh tay.")
        guard let selected = editor.timeline?.blocks.last, selected.isCombined else {
            throw CutError.message("Cần có khối để kiểm tra Tách theo lựa chọn.")
        }
        editor.select(.video(selected.segment))
        editor.separateClips()
        try require(editor.timeline?.blocks.count == 103 && editor.timeline?.blocks.contains(where: \.isCombined) == true,
                    "Tách khi có lựa chọn chỉ được mở khối đã chọn.")
        editor.separateClips()
        try require(editor.timeline?.blocks.count == editor.timeline?.clips.count,
                    "Tách khi bỏ lựa chọn phải mở hết các khối còn lại.")
        editor.cutPauses()
        try require(editor.timeline?.blocks.count == 4 && editor.timeline?.clips == withTake.clips,
                    "Cắt lại phải gom các đoạn do Trim Pauses tạo ra và giữ bốn khối chỉnh tay.")

        editor.showProjectBrowser()
        let duplicate = try store.duplicate(id)
        for project in [id, duplicate] {
            let reopened = EditorModel(projectStore: store)
            reopened.openProject(project)
            try await settle(reopened)
            try require(reopened.timeline?.blocks.count == 4 && reopened.timeline?.clips == withTake.clips
                        && reopened.pauseCutMessage != nil,
                        "Mở lại dự án hoặc bản sao phải giữ các khối, nguồn phát và ngưỡng cắt.")
            reopened.minimumPause = 0.65
            try require(reopened.duration > withTake.duration,
                        "Dự án đã lưu vẫn phải trả lại được khoảng nghỉ khi tăng ngưỡng.")
        }
        print("PASS  Gom và tách hơn 300 đoạn, xuất MP4, giữ chỉnh sửa khi đổi ngưỡng và mở lại dự án")
    }

    @MainActor
    private static func checkShortcutsAndRecordingArea() throws {
        let defaults = UserDefaults(suiteName: "cut-test-\(UUID().uuidString)")!
        defer { defaults.removeObject(forKey: "shortcuts") }
        let undo = Shortcut("z", .command), redo = Shortcut("z", [.command, .shift])
        defaults.set(try JSONEncoder().encode(["delete": undo, "export": redo]), forKey: "shortcuts")
        let store = ShortcutStore(defaults: defaults)
        try require(store[.combineClips] == Shortcut("g", .option)
                    && store[.separateClips] == Shortcut("g", [.option, .shift]),
                    "Ghép và Tách phải có phím tắt mặc định riêng.")
        try require(store[.delete] == CutCommand.delete.defaultShortcut && store[.export] == CutCommand.export.defaultShortcut,
                    "Phím đã lưu trùng Hoàn tác hoặc Làm lại phải trở về mặc định.")
        let custom = Shortcut("k", .command)
        store.set(custom, for: .export)
        store.set(undo, for: .export)
        store.set(redo, for: .export)
        try require(undo.reservedFor == "Undo" && redo.reservedFor == "Redo" && store[.export] == custom,
                    "Không được gán phím Hoàn tác hoặc Làm lại cho lệnh khác.")

        let frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        let windows = [AppWindow(id: 2, process: 1, frame: frame), AppWindow(id: 3, process: 1, frame: frame)]
        let area = AppArea(window: 1, unit: CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
        try require(AppScene(windows: windows, area: area, displays: [(1, frame)]) == nil
                    && AppScene(windows: windows, area: nil, displays: [(1, frame)]) != nil,
                    "Mất cửa sổ đã chọn vùng không được tự chuyển sang quay cả ứng dụng.")
        print("PASS  Giữ phím Hoàn tác và Làm lại, giữ phạm vi quay đã chọn")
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

    private static func checkTimelineLookups() throws {
        let clips = (0..<1_000).map { index in
            let start = Double(index) * 5
            return Span(start: start, end: start + Double(index % 4 + 1))
        }
        // Duplicate timestamps exercise the same tie rule as a linear nearest search.
        let pictures = (0..<1_000).map { index in Span(start: Double(index / 2) * 9, end: 0) }
        for index in 0..<4_000 {
            let time = Double(index) * 1.25 - 4
            let end = time + Double(index % 90 + 1)
            let linearVisible = clips.indices.filter { clips[$0].end > time && clips[$0].start < end }
            let linearHit = clips.firstIndex { $0.start <= time && time < $0.end }
            let linearNearest = pictures.indices.min { abs(pictures[$0].start - time) < abs(pictures[$1].start - time) }
            try require(Array(TimelineLookup.visible(clips, from: time, to: end, start: \.start, end: \.end)) == linearVisible,
                        "Khoảng clip đang thấy phải khớp phép quét tuần tự ở mốc \(time).")
            try require(TimelineLookup.hit(time, in: clips, start: \.start, end: \.end) == linearHit,
                        "Vị trí bấm phải tìm đúng clip hoặc khoảng trống ở mốc \(time).")
            try require(TimelineLookup.nearest(time, in: pictures, at: \.start) == linearNearest,
                        "Ảnh gần nhất phải khớp phép quét tuần tự ở mốc \(time).")
        }
        let empty: [Span] = []
        try require(TimelineLookup.visible(empty, from: 0, to: 100, start: \.start, end: \.end).isEmpty
                    && TimelineLookup.hit(0, in: empty, start: \.start, end: \.end) == nil
                    && TimelineLookup.nearest(0, in: empty, at: \.start) == nil,
                    "Các phép tìm phải xử lý được track và danh sách ảnh trống.")

        let speech = clips.map { Span(start: $0.start + 0.2, end: $0.end - 0.2) }
        let timeline = CutTimeline(source: Span(start: 0, end: 5_000), speech: speech, minimumPause: 0.65)
        guard timeline.blocks.count == 1_000, let moving = timeline.blocks.first else {
            throw CutError.message("Cần 1.000 đoạn để thử tốc độ tra cứu và kéo.")
        }
        let clock = ContinuousClock()
        let start = clock.now
        var checksum = 0.0
        for index in 0..<20_000 {
            let time = Double(index % 5000) + 0.7
            checksum += Double(TimelineLookup.visible(clips, from: time, to: time + 60, start: \.start, end: \.end).count)
            checksum += Double(TimelineLookup.nearest(time, in: pictures, at: \.start) ?? 0)
            checksum += timeline.movePosition(for: moving, near: time) ?? 0
        }
        try require(checksum > 0 && start.duration(to: clock.now) < .seconds(4),
                    "20.000 lượt tìm vùng nhìn, ảnh và đích kéo trên 1.000 đoạn phải xong trong 4 giây.")
        print("PASS  Tra vùng nhìn, ảnh gần nhất, vị trí bấm và đích kéo trên 1.000 đoạn")
    }

    private static func checkRemovedPausesMessage() throws {
        let cases: [(Double, String)] = [(59.99, "59.99 s"), (60, "1 min 0 s"),
                                        (1621.63, "27 min 2 s"), (3805, "1 h 3 min 25 s")]
        for (seconds, label) in cases {
            try require(removedPausesMessage(seconds) == "Removed \(label) of pauses from the original.",
                        "Cách ghi thời lượng cắt ở mốc \(seconds) phải là \(label).")
        }
        print("PASS  Ghi thời lượng cắt bằng giây, phút và giờ")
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
        let short = CutTimeline(source: Span(start: 0, end: 2), speech: [], minimumPause: nil)
            .applying(VideoEdits(deletions: [Span(start: 0, end: 1), Span(start: 1.2, end: 2)]))
        let line = "một hai ba bốn năm sáu bảy tám chín"
        let crowded = short.captionsAt30FPS([Caption(text: line, span: Span(start: 0.5, end: 1.5))])
        try require(crowded.count == 6 && crowded.map(\.text).joined(separator: " ") == line,
                    "Sáu khung hình phụ đề phải giữ đủ chín từ đã gõ.")
        let retained = CutTimeline(source: bounds, speech: [], minimumPause: 0.65)
        let disabled = CutTimeline(source: bounds, speech: speech, minimumPause: nil)
        try require(retained.duration == 12 && disabled.duration == 12, "Giữ nguồn khi tắt cắt hoặc không có lời.")

        let span = Span(start: 0, end: 0.4)
        let typed = "Các báo cáochuyên ngành tâm lý học, nâng cao hiệu suất.Tất cả đều dùng Facebook, deadline ở plancub.com."
            + " Tôi khôngg biết làngười nào. Hoà và thuý vẫn đúng, hóan thì sai, tôi hoc nhiều, ngừơi ta."
        let problems = proofreader.problems(in: typed) { ["deadline"].contains($0) }
        let firsts = Dictionary(uniqueKeysWithValues: problems.map { ($0.word, $0.sure ? $0.choices[0] : "?") })
        try require(firsts == ["cáochuyên": "cáo chuyên", "suất.Tất": "suất. Tất", "khôngg": "không", "làngười": "là người",
                               "hóan": "hoán", "hoc": "?", "ngừơi": "người"], "Dò chữ dính và sai chính tả: \(firsts)")
        try require(problems[0].before == "Các báo " && problems[0].after.hasPrefix(" ngành tâm lý"), "Sai đoạn quanh chữ: \(problems[0])")
        let repaired = VietnameseProofreader.fix(typed + " cáochuyên cáochuyênn", with: ["cáochuyên": "cáo chuyên", "suất.Tất": "suất. Tất", "hoc": "hoc"])
        try require(repaired.hasPrefix("Các báo cáo chuyên ngành") && repaired.contains("suất. Tất")
                    && repaired.hasSuffix("cáo chuyên cáochuyênn"), "Sửa chữ trong văn bản: \(repaired)")
        let addresses = "https://example.com/cáochuyên cáochuyên@example.com #cáochuyên www.example.com/cáochuyên"
        let prose = VietnameseProofreader.fix("Các báo cáochuyên \(addresses) cáochuyên", with: ["cáochuyên": "cáo chuyên"])
        try require(prose == "Các báo cáo chuyên \(addresses) cáo chuyên", "Sửa chữ thường phải giữ nguyên địa chỉ và hashtag.")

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

    private static func verifyMeetingExport(scratch: URL) async throws {
        let source = try await SourceVideo(url: scratch.appendingPathComponent("zoom.mp4"))
        let speech = [Span(start: 0.4, end: 2), Span(start: 3.5, end: 5), Span(start: 6.5, end: 7.6)]
        let timeline = CutTimeline(source: source.bounds, speech: speech, minimumPause: 0.65)
        let folder = scratch.appendingPathComponent("meeting", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("meeting.mp4")
        let edit = try VideoEdit(source: source, timeline: timeline, captions: [], size: .landscape, framing: .fill)
        try await edit.export(to: file) { _ in }
        let saved = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        try require(saved == ["meeting.mp4"], "Xuất xong còn để lại tệp thừa: \(saved).")
        let made = try await SourceVideo(url: file)
        try require(timeline.cutCount == 2 && abs(made.frameRate - 25) < 0.2 && made.size == OutputSize.landscape.dimensions
                    && abs(made.bounds.duration - timeline.duration) < 0.08
                    && abs((made.audioRange?.duration.seconds ?? 0) - timeline.duration) < 0.08,
                    "Video 25 hình mỗi giây cần giữ nhịp hình và đủ tiếng: \(made.frameRate), \(made.bounds.duration), dự kiến \(timeline.duration).")
        let captioned = try VideoEdit(source: source, timeline: timeline, captions: [Caption(text: "chữ", span: Span(start: 0.5, end: 1))],
                                      size: .landscape, framing: .fill)
        try require(captioned.video.frameDuration == CMTime(value: 1, timescale: 30), "Phụ đề từng chữ cần 30 hình mỗi giây.")

        try FileManager.default.removeItem(at: file)
        let export = Task { try await edit.export(to: file) { _ in } }
        try await Task.sleep(for: .milliseconds(150))
        export.cancel()
        let stopped = await export.result
        guard case .failure = stopped else { throw CutError.message("Lệnh hủy xuất không có tác dụng.") }
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        try require(left.isEmpty, "Hủy xuất còn để lại tệp: \(left).")
        print("PASS  Video họp 25 hình mỗi giây giữ nhịp hình, tiếng khớp, hủy giữa chừng không để lại tệp")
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
