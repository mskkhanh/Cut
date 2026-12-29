import AVFoundation
import Foundation
import SwiftUI

/// Clones a macOS voice with the real engine. Install the engine from the Voice window first.
enum VoiceTest {
    static func run(resources: URL, video: URL, scratch: URL) async throws {
        try checkTextSize()
        try require(VoiceStore.title(of: "\n  Xin chào: a/b.\nDòng hai") == "Xin chào a b", "Tên tệp lấy từ dòng đầu.")
        try require(VoiceStore.title(of: "…") == "Voice", "Tên tệp khi văn bản không có chữ.")
        try require(VoiceStore.title(of: String(repeating: "dài ", count: 40)).count < 48, "Tên tệp dài quá.")

        let arrivals = Arrivals()
        try await VoiceProcess.run(URL(fileURLWithPath: "/bin/bash"),
                                   ["-c", "for i in 1 2 3; do echo PROGRESS $i 4; sleep 0.4; done; printf 'PROGRESS 4 4'"]) { arrivals.add($0) }
        let times = arrivals.all
        try require(times.map(\.value) == [0.25, 0.5, 0.75, 1] && times[1].date.timeIntervalSince(times[0].date) > 0.2
                    && times[2].date.timeIntervalSince(times[1].date) > 0.2, "Tiến độ phải đến ngay trong lúc chạy.")
        print("PASS  Tiến độ đọc giọng được báo ngay trong lúc chạy")

        guard VoiceStore.local.hasEngine else {
            throw CutError.message("Chưa có bộ đọc giọng. Mở Cut → Voice → Download rồi chạy lại.")
        }
        let files = FileManager.default
        let store = VoiceStore(support: scratch.appendingPathComponent("voice"), output: scratch.appendingPathComponent("readings"))
        try files.createDirectory(at: store.support, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: store.engine, withDestinationURL: VoiceStore.local.engine)

        let draft = try await store.prepareSample(from: scratch.appendingPathComponent("voice-sample.aiff"))
        try require(letters(draft.words).hasPrefix("xin chào các bạn hôm nay mình sẽ chia sẻ"), "Nghe sai mẫu: \(draft.words)")
        try require(store.voices().isEmpty, "Chưa lưu thì chưa có giọng.")
        let voice = try store.save(draft, named: "Linh", words: draft.words)
        try require(!files.fileExists(atPath: draft.sample.path), "Lưu xong phải dọn mẫu tạm.")
        try require(store.voices() == [voice], "Giọng vừa tạo phải có trong danh sách.")
        do {
            _ = try await store.prepareSample(from: scratch.appendingPathComponent("silence.wav"))
            throw CutError.message("Bản ghi im lặng không được tạo thành giọng.")
        } catch { try require(error.localizedDescription.contains("too quiet"), error.localizedDescription) }
        try require(store.voices() == [voice], "Mẫu hỏng không được để lại giọng.")
        print("PASS  Tạo giọng từ tệp âm thanh và từ chối mẫu im lặng")

        setenv("CUT_VOICE_SEED", "3", 1)
        let text = "Hôm nay trời đẹp. Tôi đang lập kế hoạch. ✅🖊️"
        let reading = Arrivals()
        let mp3 = try await store.read(text, with: voice, format: .mp3, pace: .podcast) { reading.add($0) }
        let progress = reading.all.map(\.value)
        try require(progress.first == 0 && progress.last == 1
                    && zip(progress, progress.dropFirst()).allSatisfy { $0 <= $1 }, "Tiến độ phải tăng đến 100%.")
        let numbers = "Giá là 499.000đ, bắt đầu lúc 8 giờ ngày 24/12."
        let wav = try await store.read(numbers, with: voice, format: .wav, pace: .normal) { _ in }
        try require(mp3.lastPathComponent == text + ".mp3", mp3.lastPathComponent)
        try require(Set(store.readings()) == [mp3, wav], "Danh sách phải có cả hai tệp.")
        let mp3Stats = try audioStats(mp3)
        let wavStats = try audioStats(wav)
        try require(mp3Stats.bitsPerSecond >= 128_000, "MP3 có bitrate quá thấp: \(mp3Stats.bitsPerSecond) bit/s.")
        try require((-27 ... -10).contains(mp3Stats.rms) && (-27 ... -10).contains(wavStats.rms),
                    "Mức RMS ngoài khoảng nghe thử: MP3 \(mp3Stats.rms) dBFS, WAV \(wavStats.rms) dBFS.")
        let heard = try await transcribe(mp3, resources: resources, scratch: scratch)
        try require(letters(heard) == "hôm nay trời đẹp tôi đang lập kế hoạch", "Đọc sai: \(heard)")
        let price = try await transcribe(wav, resources: resources, scratch: scratch)
        let digits = price.filter(\.isNumber)
        try require(digits.contains("499") && digits.hasSuffix("2412"),
                    "Đọc sai số: \(price)")
        print("PASS  Bỏ emoji khi đọc, đọc đúng giá và ngày, kiểm tra bitrate và mức âm")

        let long = Task {
            try await store.read(String(repeating: text + "\n\n", count: 30), with: voice, format: .wav, pace: .normal) { _ in }
        }
        try await Task.sleep(for: .seconds(2))
        let start = Date.now
        long.cancel()
        do {
            _ = try await long.value
            throw CutError.message("Việc đọc phải dừng khi bấm hủy.")
        } catch is CancellationError {}
        try require(Date.now.timeIntervalSince(start) < 2, "Hủy mất quá lâu.")
        try require(try files.contentsOfDirectory(atPath: store.output.path).count == 2, "Hủy phải xóa tệp dở dang.")
        print("PASS  Hủy giữa chừng dừng ngay và không để lại tệp dở dang")

        try await addToTimeline(wav, video: video)
        print("PASS  Đặt giọng đọc vào chỗ trống trên timeline")
    }

    private static func checkTextSize() throws {
        let suite = "Cut.VoiceTest.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw CutError.message("Không tạo được bộ tùy chọn thử.") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let size = AppStorage(wrappedValue: VoiceTextSize.standard, VoiceTextSize.key, store: defaults)
        try require(size.wrappedValue == 18, "Cỡ chữ Voice mặc định là 18 pt.")
        try require(VoiceTextSize.changed(18, by: .smaller) == 16 && VoiceTextSize.changed(18, by: .larger) == 20,
                    "Cỡ chữ Voice đổi mỗi lần 2 pt.")
        try require(VoiceTextSize.changed(12, by: .smaller) == 12 && VoiceTextSize.changed(36, by: .larger) == 36,
                    "Cỡ chữ Voice nằm trong khoảng 12–36 pt.")
        try require(VoiceTextSize.restored(4) == 12 && VoiceTextSize.restored(80) == 36,
                    "Cỡ chữ đã lưu được đưa về khoảng hợp lệ.")
        size.wrappedValue = VoiceTextSize.changed(18, by: .larger)
        let reopened = AppStorage(wrappedValue: VoiceTextSize.standard, VoiceTextSize.key, store: defaults)
        try require(VoiceTextSize.restored(reopened.wrappedValue) == 20, "Mở lại Voice phải giữ cỡ chữ đã chọn.")
        try require(VoiceTextSize.changed(reopened.wrappedValue, by: .reset) == 18, "Đặt lại cỡ chữ về 18 pt.")
        print("PASS  Cỡ chữ Voice, giới hạn và tùy chọn đã lưu")
    }

    @MainActor
    private static func addToTimeline(_ file: URL, video: URL) async throws {
        let editor = EditorModel()
        editor.open(video, autoCaptions: false)
        for _ in 0..<300 where editor.busy || editor.duration <= 0 { try await Task.sleep(for: .milliseconds(20)) }
        try await editor.addVoice(file)
        try require(editor.musicClips.count == 1 && editor.musicClips[0].volume == 1, "Cần một đoạn giọng ở âm lượng đủ.")
        try await editor.addVoice(file)
        let clips = editor.musicClips.sorted { $0.start < $1.start }
        try require(clips.count == 2 && clips[1].start >= clips[0].end - 0.001, "Hai đoạn giọng không được đè nhau.")
        editor.undo()
        try require(editor.musicClips.count == 1, "Hoàn tác phải bỏ đoạn vừa thêm.")
    }

    private static func transcribe(_ file: URL, resources: URL, scratch: URL) async throws -> String {
        let output = scratch.appendingPathComponent("heard-\(file.pathExtension)")
        let whisper = resources.deletingLastPathComponent().appendingPathComponent("Helpers/whisper-cli")
        try await VoiceProcess.run(whisper, [
            "-m", resources.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin").path,
            "-l", "vi", "-nt", "-np", "-otxt", "-of", output.path, "-f", file.path,
        ]) { _ in }
        return try String(contentsOf: output.appendingPathExtension("txt"), encoding: .utf8)
    }

    private static func audioStats(_ url: URL) throws -> (bitsPerSecond: Double, rms: Double) {
        let audio = try AVAudioFile(forReading: url)
        guard audio.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 8192),
              let samples = buffer.floatChannelData?[0] else {
            throw CutError.message("Cần âm thanh mono.")
        }
        var count = 0
        var power = 0.0
        while audio.framePosition < audio.length {
            try audio.read(into: buffer)
            if buffer.frameLength == 0 { break }
            for i in 0..<Int(buffer.frameLength) {
                let sample = Double(samples[i])
                power += sample * sample
            }
            count += Int(buffer.frameLength)
        }
        try require(count > 0, "Tệp không có âm thanh.")
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let duration = Double(count) / audio.processingFormat.sampleRate
        return (Double(bytes) * 8 / duration, 10 * log10(power / Double(count)))
    }

    private static func letters(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased()
            .components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw CutError.message(message) }
    }
}

private final class Arrivals: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(value: Double, date: Date)] = []
    func add(_ value: Double) { lock.withLock { values.append((value, Date())) } }
    var all: [(value: Double, date: Date)] { lock.withLock { values } }
}
