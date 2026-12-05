import AVFoundation
import Foundation

enum CutError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): text
        }
    }
}

struct Span: Codable, Hashable, Sendable {
    var start: Double
    var end: Double

    var duration: Double { max(0, end - start) }

    func intersection(_ other: Self) -> Self? {
        let span = Span(start: max(start, other.start), end: min(end, other.end))
        return span.duration > 0 ? span : nil
    }

    var timeRange: CMTimeRange {
        let from = CMTime(seconds: start, preferredTimescale: 60_000)
        let to = CMTime(seconds: end, preferredTimescale: 60_000)
        return CMTimeRange(start: from, end: to)
    }
}

struct Caption: Codable, Identifiable, Sendable {
    var id = UUID()
    var text: String
    var span: Span
    var recordingID: UUID?
    var confidence: Double = 1
    var needsReview = false
    var suggestions: [String] = []
}

struct VideoSegment: Codable, Hashable, Sendable {
    var source: Span
    var recordingID: UUID?
}

struct TimelineClip: Identifiable {
    var id: VideoSegment { segment }
    let segment: VideoSegment
    let start: Double
    var source: Span { segment.source }
    var recordingID: UUID? { segment.recordingID }
    var end: Double { start + source.duration }
}

struct VideoEdits: Codable {
    var splits: [Double] = []
    var deletions: [Span] = []
}

enum VideoInsertionPoint: Codable, Sendable {
    case before(recordingID: UUID?, sourceTime: Double, primaryTime: Double)
    case append
}

enum VideoPlacement: Codable {
    case insert(UUID, at: VideoInsertionPoint)
    case move(VideoSegment, to: VideoInsertionPoint)

    var insertedRecordingID: UUID? {
        if case .insert(let id, _) = self { return id }
        return nil
    }
}

struct CutTimeline: Sendable {
    static let speechPadding = 0.18

    let source: Span
    private let segments: [VideoSegment]
    var kept: [Span] { segments.filter { $0.recordingID == nil }.map(\.source) }

    init(source: Span, speech: [Span], minimumPause: Double?) {
        self.source = source
        guard let minimumPause, !speech.isEmpty else {
            segments = [VideoSegment(source: source)]
            return
        }

        let ordered = speech.compactMap { $0.intersection(source) }.sorted { $0.start < $1.start }
        guard let first = ordered.first, let last = ordered.last else {
            segments = [VideoSegment(source: source)]
            return
        }

        var previousEnd = first.end
        var currentStart = first.start - source.start >= minimumPause
            ? max(source.start, first.start - Self.speechPadding) : source.start
        var ranges: [Span] = []
        for next in ordered.dropFirst() {
            if next.start - previousEnd >= minimumPause {
                ranges.append(Span(start: currentStart, end: previousEnd + Self.speechPadding))
                currentStart = next.start - Self.speechPadding
            }
            previousEnd = max(previousEnd, next.end)
        }
        let speechEnd = max(last.end, previousEnd)
        let end = source.end - speechEnd >= minimumPause
            ? min(source.end, speechEnd + Self.speechPadding) : source.end
        ranges.append(Span(start: currentStart, end: end))
        segments = ranges.map { VideoSegment(source: $0) }
    }

    private init(source: Span, segments: [VideoSegment]) {
        self.source = source
        self.segments = segments
    }

    var clips: [TimelineClip] {
        var offset = 0.0
        return segments.map { segment in
            defer { offset += segment.source.duration }
            return TimelineClip(segment: segment, start: offset)
        }
    }

    // Joining adjacent ranges keeps a manual split from interrupting captions or audio.
    var continuousClips: [TimelineClip] {
        var runs: [VideoSegment] = []
        for segment in segments {
            if let last = runs.indices.last, runs[last].recordingID == segment.recordingID,
               abs(runs[last].source.end - segment.source.start) < 0.000001 {
                runs[last].source.end = segment.source.end
            } else {
                runs.append(segment)
            }
        }
        return CutTimeline(source: source, segments: runs).clips
    }

    var continuousRanges: [Span] { continuousClips.filter { $0.recordingID == nil }.map(\.source) }

    var duration: Double { segments.reduce(0) { $0 + $1.source.duration } }
    var shortenedBy: Double { max(0, source.duration - duration) }
    var cutCount: Int {
        let ranges = continuousRanges
        guard let first = ranges.first, let last = ranges.last else { return 1 }
        return ranges.count - 1 + (first.start > source.start ? 1 : 0)
            + (last.end < source.end ? 1 : 0)
    }

    func applying(_ edits: VideoEdits) -> Self {
        let minimum = 1.0 / 30 - 0.000001
        let remaining = edits.deletions.reduce(kept) { ranges, deletion in
            ranges.flatMap { range -> [Span] in
                guard let overlap = range.intersection(deletion) else { return [range] }
                return [Span(start: range.start, end: overlap.start),
                        Span(start: overlap.end, end: range.end)].filter { $0.duration >= minimum }
            }
        }
        let splits = edits.splits.sorted()
        let edited = remaining.flatMap { range -> [Span] in
            var start = range.start
            var pieces: [Span] = []
            for point in splits where point - start >= minimum && range.end - point >= minimum {
                pieces.append(Span(start: start, end: point))
                start = point
            }
            pieces.append(Span(start: start, end: range.end))
            return pieces
        }
        return CutTimeline(source: source, segments: edited.map { VideoSegment(source: $0) })
    }

    func insertionPosition(near position: Double, snapDistance: Double = 0) -> Double {
        let time = min(duration, max(0, position))
        let clips = self.clips
        let boundaries = clips.map(\.start) + [duration]
        if let boundary = boundaries.min(by: { abs($0 - time) < abs($1 - time) }),
           abs(boundary - time) <= snapDistance {
            return boundary
        }
        guard let clip = clips.first(where: { $0.start <= time && time < $0.end }) else { return time }
        let frame = 1.0 / 30
        let aligned = clip.start + ((time - clip.start) / frame).rounded() * frame
        if aligned - clip.start < frame - 0.000001 { return clip.start }
        if clip.end - aligned < frame - 0.000001 { return clip.end }
        return aligned
    }

    func insertionPoint(at position: Double) -> VideoInsertionPoint {
        let time = insertionPosition(near: position)
        guard let clip = clip(at: time) else { return .append }
        let sourceTime = clip.source.start + (time - clip.start)
        let primaryTime = clip.recordingID == nil ? sourceTime
            : clips.first { $0.start >= time && $0.recordingID == nil }?.source.start ?? source.end
        return .before(recordingID: clip.recordingID, sourceTime: sourceTime, primaryTime: primaryTime)
    }

    func movePosition(for segment: VideoSegment, near position: Double) -> Double? {
        guard position.isFinite, let index = segments.firstIndex(of: segment) else { return nil }
        let boundaries = clips.map(\.start) + [duration]
        guard let target = boundaries.indices.min(by: {
            abs(boundaries[$0] - position) < abs(boundaries[$1] - position)
        }), target != index, target != index + 1 else { return nil }
        return boundaries[target]
    }

    func inserting(_ recording: CutTimeline, id: UUID, at point: VideoInsertionPoint) -> Self {
        placing(recording.kept.map { VideoSegment(source: $0, recordingID: id) }, in: segments, at: point)
    }

    func moving(_ clip: VideoSegment, to point: VideoInsertionPoint) -> Self {
        var remaining: [VideoSegment] = []
        var moving: [VideoSegment] = []
        for segment in segments {
            guard segment.recordingID == clip.recordingID, let overlap = segment.source.intersection(clip.source) else {
                remaining.append(segment)
                continue
            }
            if overlap.start - segment.source.start > 0.000001 {
                remaining.append(VideoSegment(source: Span(start: segment.source.start, end: overlap.start),
                                              recordingID: segment.recordingID))
            }
            moving.append(VideoSegment(source: overlap, recordingID: segment.recordingID))
            if segment.source.end - overlap.end > 0.000001 {
                remaining.append(VideoSegment(source: Span(start: overlap.end, end: segment.source.end),
                                              recordingID: segment.recordingID))
            }
        }
        guard !moving.isEmpty else { return self }
        return placing(moving, in: remaining, at: point)
    }

    private func placing(_ additions: [VideoSegment], in remaining: [VideoSegment], at point: VideoInsertionPoint) -> Self {
        var content = remaining
        let target: Int
        switch point {
        case .before(let recordingID, let time, let primaryTime):
            target = Self.insertionIndex(in: &content, recordingID: recordingID, at: time)
                ?? Self.insertionIndex(in: &content, recordingID: nil, at: primaryTime)
                ?? content.endIndex
        case .append:
            target = content.endIndex
        }
        content.insert(contentsOf: additions, at: target)
        return CutTimeline(source: source, segments: content)
    }

    private static func insertionIndex(in content: inout [VideoSegment], recordingID: UUID?, at time: Double) -> Int? {
        if let index = content.firstIndex(where: {
            $0.recordingID == recordingID && abs($0.source.start - time) < 0.000001
        }) { return index }
        if let index = content.firstIndex(where: {
            $0.recordingID == recordingID && $0.source.start < time && $0.source.end > time + 0.000001
        }) {
            let end = content[index].source.end
            content[index].source.end = time
            content.insert(VideoSegment(source: Span(start: time, end: end), recordingID: recordingID), at: index + 1)
            return index + 1
        }
        return content.indices.filter { content[$0].recordingID == recordingID && content[$0].source.start > time }
            .min { content[$0].source.start < content[$1].source.start }
    }

    func clip(at outputTime: Double) -> TimelineClip? {
        clips.first { $0.start <= outputTime && outputTime < $0.end }
    }

    func splitPoint(at outputTime: Double) -> Double? {
        splitTarget(at: outputTime)?.time
    }

    func splitTarget(at outputTime: Double) -> (clip: TimelineClip, time: Double)? {
        let frame = 1.0 / 30
        let time = (outputTime / frame).rounded() * frame
        guard let clip = clip(at: time), time - clip.start >= frame - 0.000001,
              clip.end - time >= frame - 0.000001 else { return nil }
        return (clip, clip.source.start + time - clip.start)
    }

    func outputTime(for sourceTime: Double, recordingID: UUID? = nil) -> Double? {
        clips.first { $0.recordingID == recordingID && $0.source.start <= sourceTime && sourceTime < $0.source.end }
            .map { $0.start + sourceTime - $0.source.start }
    }

    func deletionSpans(for selection: Set<UUID>, in captions: [Caption], recordingID: UUID? = nil) -> [Span] {
        var result: [Span] = []
        let words = captions.filter { $0.recordingID == recordingID }
        for clip in continuousClips where clip.recordingID == recordingID {
            var current: Span?
            for caption in words {
                guard let overlap = clip.source.intersection(caption.span), overlap.duration >= 0.009 else { continue }
                if selection.contains(caption.id) {
                    current = Span(start: current?.start ?? overlap.start, end: max(current?.end ?? overlap.end, overlap.end))
                } else if let finished = current {
                    result.append(finished)
                    current = nil
                }
            }
            if let current { result.append(current) }
        }
        return result
    }

    func captionPositions(_ captions: [Caption]) -> [UUID: Double] {
        var positions: [UUID: Double] = [:]
        let words = Dictionary(grouping: captions, by: \.recordingID)
        for clip in continuousClips {
            for caption in words[clip.recordingID, default: []] where positions[caption.id] == nil {
                if let overlap = clip.source.intersection(caption.span), overlap.duration >= 0.009 {
                    positions[caption.id] = clip.start + overlap.start - clip.source.start
                }
            }
        }
        return positions
    }

    func remap(_ captions: [Caption]) -> [Caption] {
        var mapped: [Caption] = []
        let grouped = Dictionary(grouping: captions, by: \.recordingID)
        for clip in continuousClips {
            for original in grouped[clip.recordingID, default: []] {
                guard let overlap = original.span.intersection(clip.source), overlap.duration >= 0.009 else { continue }
                let words = original.text.split(whereSeparator: \.isWhitespace)
                guard !words.isEmpty else { continue }
                let length = overlap.duration / Double(words.count)
                for (index, word) in words.enumerated() {
                    var caption = original
                    caption.text = String(word)
                    caption.span = Span(
                        start: clip.start + overlap.start - clip.source.start + Double(index) * length,
                        end: clip.start + overlap.start - clip.source.start + Double(index + 1) * length
                    )
                    mapped.append(caption)
                }
            }
        }
        return mapped
    }

    func captionsAt30FPS(_ captions: [Caption]) -> [Caption] {
        let frameRate = 30.0
        let frameCount = Int(ceil(duration * frameRate))
        var result: [Caption] = []
        var nextFrame = 0
        for var caption in remap(captions).sorted(by: { $0.span.start < $1.span.start }) {
            let firstFrame = max(nextFrame, Int((caption.span.start * frameRate).rounded()))
            guard firstFrame < frameCount else { break }
            let endFrame = min(frameCount, max(firstFrame + 1, Int((caption.span.end * frameRate).rounded())))
            if let previous = result.indices.last {
                result[previous].span.end = min(result[previous].span.end, Double(firstFrame) / frameRate)
            }
            caption.span = Span(start: Double(firstFrame) / frameRate, end: Double(endFrame) / frameRate)
            result.append(caption)
            nextFrame = firstFrame + 1
        }
        return result
    }
}

enum OutputSize: String, Codable, CaseIterable, Identifiable, Sendable {
    case fullHD, hd, square, portrait, landscape, original

    var id: Self { self }
    var dimensions: CGSize {
        switch self {
        case .fullHD: CGSize(width: 1080, height: 1920)
        case .hd: CGSize(width: 720, height: 1280)
        case .square: CGSize(width: 1080, height: 1080)
        case .portrait: CGSize(width: 1080, height: 1350)
        case .landscape, .original: CGSize(width: 1920, height: 1080)
        }
    }
    var ratio: String {
        switch self {
        case .fullHD, .hd: "9:16"
        case .square: "1:1"
        case .portrait: "4:5"
        case .landscape: "16:9"
        case .original: "Original"
        }
    }
    func dimensions(for sourceSize: CGSize?) -> CGSize {
        self == .original ? sourceSize ?? dimensions : dimensions
    }

    func menuLabel(for sourceSize: CGSize?) -> String {
        guard self == .original, let sourceSize else { return menuLabel }
        return "Original · \(Int(sourceSize.width)) × \(Int(sourceSize.height))"
    }

    var label: String { "\(Int(dimensions.width)) × \(Int(dimensions.height))" }
    var menuLabel: String { self == .original ? "Original" : "\(label) · \(ratio)" }
    var shortLabel: String {
        switch self {
        case .fullHD: "1080"
        case .hd: "720"
        case .square, .portrait, .landscape: ratio
        case .original: "Original"
        }
    }
}

enum Framing: String, Codable, CaseIterable, Identifiable, Sendable {
    case fill, fit
    var id: Self { self }
    var label: String { self == .fill ? "Fill" : "Fit" }
}

func cutClock(_ time: Double) -> String {
    let elapsed = Int(max(0, time))
    return String(format: "%02d:%02d", elapsed / 60, elapsed % 60)
}

enum SubtitleStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case outline, yellow, shadow, pop, slide

    var id: Self { self }
    var label: String {
        switch self {
        case .outline: "Bold Outline"
        case .yellow: "Yellow Outline"
        case .shadow: "Shadow"
        case .pop: "Pop"
        case .slide: "Slide Up"
        }
    }

    var strokePercent: Double { self == .shadow ? 12 : 23 }

    func animation(elapsed: Double, duration: Double, width: CGFloat) -> (scale: CGFloat, y: CGFloat, opacity: CGFloat) {
        guard duration >= 0.09 else { return (1, 0, 1) }
        let phase = min(1, max(0, elapsed) / min(0.16, duration * 0.6))
        switch self {
        case .pop:
            return (1 - 0.13 * (1 - phase) + 0.16 * sin(.pi * phase), 0, 1)
        case .slide:
            let remaining = pow(1 - phase, 3)
            return (1, -width * 0.027 * remaining, 1 - 0.36 * remaining)
        default:
            return (1, 0, 1)
        }
    }
}
