import AVFoundation
import Foundation

enum CutError: LocalizedError {
    case message(String)
    case recordingAreaUnavailable

    var errorDescription: String? {
        switch self {
        case .message(let text): text
        case .recordingAreaUnavailable: "The selected window closed. Select an area again."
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
    /// Nil in older transcripts. An empty string marks a recognized word without punctuation.
    var trailingPunctuation: String?

    static func trailingMarks(in text: String) -> String {
        String(text.reversed().prefix(while: \.isPunctuation).reversed())
    }
}

/// Finds the words inside a clip without looking at every word of a long recording.
struct CaptionIndex {
    private let captions: [Caption]
    /// The latest end among each word and the ones before it.
    private let ends: [Double]

    init(_ captions: [Caption]) {
        self.captions = captions.sorted { $0.span.start < $1.span.start }
        var latest = -Double.infinity
        ends = self.captions.map { caption in
            latest = max(latest, caption.span.end)
            return latest
        }
    }

    static func byRecording(_ captions: [Caption]) -> [UUID?: Self] {
        Dictionary(grouping: captions, by: \.recordingID).mapValues(Self.init)
    }

    /// In order of their start. A short word next to a longer one may end before the span.
    func words(in span: Span) -> ArraySlice<Caption> {
        let first = TimelineLookup.lowerBound(ends.count) { ends[$0] <= span.start }
        let last = TimelineLookup.lowerBound(captions.count) { captions[$0].span.start < span.end }
        return captions[first..<max(first, last)]
    }
}

struct VideoSegment: Codable, Hashable, Sendable {
    var source: Span
    var recordingID: UUID?
}

struct TimelineClip: Identifiable, Equatable, Sendable {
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
    let clips: [TimelineClip]
    let duration: Double
    private(set) var blocks: [VideoBlock]
    var kept: [Span] { segments.filter { $0.recordingID == nil }.map(\.source) }

    init(source: Span, speech: [Span], minimumPause: Double?) {
        guard let minimumPause, !speech.isEmpty else {
            self.init(source: source, segments: [VideoSegment(source: source)])
            return
        }

        let ordered = speech.compactMap { $0.intersection(source) }.sorted { $0.start < $1.start }
        guard let first = ordered.first, let last = ordered.last else {
            self.init(source: source, segments: [VideoSegment(source: source)])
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
        self.init(source: source, segments: ranges.map { VideoSegment(source: $0) })
    }

    fileprivate init(source: Span, segments: [VideoSegment], blocks: [VideoBlock]? = nil) {
        self.source = source
        self.segments = segments
        clips = Self.positioned(segments)
        duration = clips.last?.end ?? 0
        self.blocks = blocks ?? Self.separateBlocks(for: clips)
    }

    private static func positioned(_ segments: [VideoSegment]) -> [TimelineClip] {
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
        return Self.positioned(runs)
    }

    var continuousRanges: [Span] { continuousClips.filter { $0.recordingID == nil }.map(\.source) }

    var shortenedBy: Double { max(0, source.duration - duration) }
    var cutCount: Int {
        let ranges = continuousRanges
        guard let first = ranges.first, let last = ranges.last else { return 1 }
        return ranges.count - 1 + (first.start > source.start ? 1 : 0)
            + (last.end < source.end ? 1 : 0)
    }

    func applying(_ edits: VideoEdits) -> Self {
        let minimum = 1.0 / 30 - 0.000001
        let remaining = deleting(edits.deletions).kept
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

    func deleting(_ deletions: [Span], recordingID: UUID? = nil) -> Self {
        CutTimeline(source: source, segments: Self.deleting(deletions, from: segments, recordingID: recordingID))
    }

    fileprivate static func deleting(_ deletions: [Span], from segments: [VideoSegment], recordingID: UUID?) -> [VideoSegment] {
        let minimum = 1.0 / 30 - 0.000001
        return deletions.reduce(segments) { segments, deletion in
            segments.flatMap { segment -> [VideoSegment] in
                guard segment.recordingID == recordingID,
                      let overlap = segment.source.intersection(deletion) else { return [segment] }
                return [Span(start: segment.source.start, end: overlap.start),
                        Span(start: overlap.end, end: segment.source.end)]
                    .filter { $0.duration >= minimum }
                    .map { VideoSegment(source: $0, recordingID: recordingID) }
            }
        }
    }

    func insertionPosition(near position: Double, snapDistance: Double = 0) -> Double {
        let time = min(duration, max(0, position))
        let boundary = nearestBlockBoundary(to: time)
        if abs(boundary - time) <= snapDistance { return boundary }
        guard let clip = clip(at: time) else { return time }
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
        guard let block = blocks.first(where: { $0.segment == segment }) else { return nil }
        return movePosition(for: block, near: position)
    }

    func movePosition(for block: VideoBlock, near position: Double) -> Double? {
        guard position.isFinite else { return nil }
        let target = nearestBlockBoundary(to: position)
        return target == block.start || target == block.end ? nil : target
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
        guard outputTime >= 0, outputTime < duration else { return nil }
        var lower = 0, upper = clips.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if clips[middle].end <= outputTime { lower = middle + 1 } else { upper = middle }
        }
        return clips[lower]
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
        let words = CaptionIndex(captions.filter { $0.recordingID == recordingID })
        for clip in continuousClips where clip.recordingID == recordingID {
            var current: Span?
            for caption in words.words(in: clip.source) {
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
        let words = CaptionIndex.byRecording(captions)
        for clip in continuousClips {
            for caption in words[clip.recordingID]?.words(in: clip.source) ?? [] where positions[caption.id] == nil {
                if let overlap = clip.source.intersection(caption.span), overlap.duration >= 0.009 {
                    positions[caption.id] = clip.start + overlap.start - clip.source.start
                }
            }
        }
        return positions
    }

    func remap(_ captions: [Caption]) -> [Caption] {
        var mapped: [Caption] = []
        let grouped = CaptionIndex.byRecording(captions)
        for clip in continuousClips {
            for original in grouped[clip.recordingID]?.words(in: clip.source) ?? [] {
                guard let overlap = original.span.intersection(clip.source), overlap.duration >= 0.009 else { continue }
                let words = original.text.split(whereSeparator: \.isWhitespace)
                guard !words.isEmpty else { continue }
                let start = clip.start + overlap.start - clip.source.start
                let frames = Int(((start + overlap.duration) * 30).rounded() - (start * 30).rounded())
                let count = min(words.count, max(1, frames))
                let length = overlap.duration / Double(count)
                for index in 0..<count {
                    var caption = original
                    caption.text = words[(index * words.count / count)..<((index + 1) * words.count / count)].joined(separator: " ")
                    if index < count - 1 || overlap.end < original.span.end { caption.trailingPunctuation = nil }
                    caption.span = Span(
                        start: start + Double(index) * length,
                        end: start + Double(index + 1) * length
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
        guard frameCount > 0 else { return [] }
        var result: [Caption] = []
        var nextFrame = 0
        for var caption in remap(captions).sorted(by: { $0.span.start < $1.span.start }) {
            if nextFrame == frameCount, let last = result.indices.last {
                result[last].text += " " + caption.text
                continue
            }
            let firstFrame = min(frameCount - 1, max(nextFrame, Int((caption.span.start * frameRate).rounded())))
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

/// A timeline tile covers a contiguous range of output clips. Media consumers use `clips`.
struct VideoBlock: Identifiable, Sendable {
    var id: VideoSegment { segment }
    let segment: VideoSegment
    let start: Double
    let end: Double
    let indices: Range<Int>
    let material: VideoMaterialRange?
    var duration: Double { end - start }
    var isCombined: Bool { indices.count > 1 }
    var recordingID: UUID? { isCombined ? nil : segment.recordingID }

    init(clips: [TimelineClip], indices: Range<Int>, material: VideoMaterialRange? = nil) {
        segment = clips[indices.lowerBound].segment
        start = clips[indices.lowerBound].start
        end = clips[indices.upperBound - 1].end
        self.indices = indices
        self.material = material
    }
}

struct VideoMaterialPoint: Sendable {
    let part: Int
    var time: Double? = nil
}

struct VideoMaterialRange: Sendable {
    let group: Int
    let start: VideoMaterialPoint
    let end: VideoMaterialPoint
}

enum VideoTrackLayout: Codable {
    // A presentation-only edit on the legacy replay. Its media stays byte-for-byte the same.
    case combined
    case arranged([Group])

    struct Group: Codable, Equatable {
        // Every part is bounded by a manual edit. The pause mask is applied during projection.
        var parts: [VideoSegment]
        var joined: Bool

        func slice(from start: VideoMaterialPoint, to end: VideoMaterialPoint) -> Self {
            let limit = end.part + (end.time == nil ? 0 : 1)
            var result = Array(parts[start.part..<limit])
            if let time = start.time, !result.isEmpty { result[0].source.start = time }
            if let time = end.time, let last = result.indices.last { result[last].source.end = time }
            return Group(parts: result.filter { $0.source.duration > 0.000001 }, joined: joined)
        }

        func partition(_ range: VideoMaterialRange) -> (before: Self, inside: Self, after: Self) {
            (slice(from: .init(part: 0), to: range.start),
             slice(from: range.start, to: range.end),
             slice(from: range.end, to: .init(part: parts.count)))
        }

        func point(in segment: VideoSegment, at time: Double) -> VideoMaterialPoint? {
            guard let index = parts.firstIndex(where: {
                $0.recordingID == segment.recordingID && $0.source.intersection(segment.source) == segment.source
            }) else { return nil }
            return VideoMaterialPoint(part: index, time: time == parts[index].source.start ? nil : time)
        }

        func deleting(_ spans: [Span], recordingID: UUID?) -> Self {
            Group(parts: CutTimeline.deleting(spans, from: parts, recordingID: recordingID), joined: joined)
        }

        static func placing(_ group: Self, in groups: inout [Self], at index: Int, point: VideoMaterialPoint) {
            let target = groups[index]
            groups.replaceSubrange(index...index, with: [
                target.slice(from: .init(part: 0), to: point), group,
                target.slice(from: point, to: .init(part: target.parts.count))
            ].filter { !$0.parts.isEmpty })
        }
    }
}

extension CutTimeline {
    func combined() -> Self {
        guard clips.count > 1 else { return self }
        var result = self
        result.blocks = [VideoBlock(clips: clips, indices: clips.indices)]
        return result
    }

    func separated() -> Self {
        var result = self
        result.blocks = Self.separateBlocks(for: clips)
        return result
    }

    private static func separateBlocks(for clips: [TimelineClip]) -> [VideoBlock] {
        clips.indices.map { VideoBlock(clips: clips, indices: $0..<($0 + 1)) }
    }

    func projecting(_ groups: [VideoTrackLayout.Group]) -> Self {
        let kept = self.kept
        var projected: [VideoSegment] = []
        var tiles: [(Range<Int>, VideoMaterialRange)] = []
        for (groupIndex, group) in groups.enumerated() {
            let first = projected.count
            var boundaries: [VideoMaterialPoint] = []
            for (index, part) in group.parts.enumerated() {
                if part.recordingID != nil {
                    projected.append(part)
                    boundaries.append(.init(part: index))
                    continue
                }
                var lower = 0, upper = kept.count
                while lower < upper {
                    let middle = (lower + upper) / 2
                    if kept[middle].end <= part.source.start { lower = middle + 1 } else { upper = middle }
                }
                var firstPiece = true
                for span in kept[lower...] {
                    guard span.start < part.source.end else { break }
                    guard let overlap = part.source.intersection(span) else { continue }
                    projected.append(VideoSegment(source: overlap))
                    boundaries.append(.init(part: index, time: firstPiece ? nil : overlap.start))
                    firstPiece = false
                }
            }
            guard first < projected.count else { continue }
            let end = VideoMaterialPoint(part: group.parts.count)
            if group.joined {
                tiles.append((first..<projected.count, .init(group: groupIndex, start: .init(part: 0), end: end)))
            } else {
                boundaries[0] = .init(part: 0)
                boundaries.append(end)
                for index in first..<projected.count {
                    tiles.append((index..<(index + 1), .init(group: groupIndex,
                        start: boundaries[index - first], end: boundaries[index - first + 1])))
                }
            }
        }
        let clips = Self.positioned(projected)
        return Self(source: source, segments: projected, blocks: tiles.map {
            VideoBlock(clips: clips, indices: $0.0, material: $0.1)
        })
    }

    func block(at time: Double) -> VideoBlock? {
        TimelineLookup.hit(time, in: blocks, start: \.start, end: \.end).map { blocks[$0] }
    }

    func blockSplitTime(at time: Double) -> Double? {
        let frame = 1.0 / 30
        let aligned = (time / frame).rounded() * frame
        let exactSeam = clip(at: time).map { abs($0.start - time) < 0.000001 } == true
        let split = exactSeam ? time : aligned
        guard let block = block(at: split), split - block.start >= frame - 0.000001,
              block.end - split >= frame - 0.000001 else { return nil }
        return split
    }

    func materialPosition(at time: Double, in groups: [VideoTrackLayout.Group]) -> (Int, VideoMaterialPoint)? {
        guard let block = block(at: time), let range = block.material, let clip = clip(at: time) else { return nil }
        if time == block.start { return (range.group, range.start) }
        let sourceTime = clip.source.start + (time - clip.start)
        return groups[range.group].point(in: clip.segment, at: sourceTime).map { (range.group, $0) }
    }

    private func nearestBlockBoundary(to time: Double) -> Double {
        guard let block = block(at: max(0, time)) else { return duration }
        return time - block.start <= block.end - time ? block.start : block.end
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

    var suggestedUse: String? {
        switch self {
        case .fullHD: "TikTok, Reels, YouTube Shorts"
        case .square: "Facebook, Instagram posts"
        case .portrait: "Facebook, Instagram feed"
        case .landscape: "YouTube, Spotify video"
        case .hd, .original: nil
        }
    }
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

func removedPausesMessage(_ seconds: Double) -> String {
    let elapsed: String
    if seconds < 60 {
        elapsed = seconds.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "en_US"))) + " s"
    } else {
        let total = Int(seconds.rounded())
        let minutesAndSeconds = "\(total / 60 % 60) min \(total % 60) s"
        elapsed = total >= 3_600 ? "\(total / 3_600) h " + minutesAndSeconds : minutesAndSeconds
    }
    return "Removed \(elapsed) of pauses from the original."
}

enum TimelineLookup {
    static func lowerBound(_ count: Int, where precedes: (Int) -> Bool) -> Int {
        var lower = 0, upper = count
        while lower < upper {
            let middle = (lower + upper) / 2
            if precedes(middle) { lower = middle + 1 } else { upper = middle }
        }
        return lower
    }

    // Intervals must be ordered, with both starts and ends ascending.
    static func visible<Element>(_ elements: [Element], from lower: Double, to upper: Double,
                                  start: KeyPath<Element, Double>, end: KeyPath<Element, Double>) -> Range<Int> {
        let first = lowerBound(elements.count) { elements[$0][keyPath: end] <= lower }
        let last = lowerBound(elements.count) { elements[$0][keyPath: start] < upper }
        return first..<max(first, last)
    }

    static func hit<Element>(_ time: Double, in elements: [Element],
                              start: KeyPath<Element, Double>, end: KeyPath<Element, Double>) -> Int? {
        let index = lowerBound(elements.count) { elements[$0][keyPath: end] <= time }
        guard index < elements.count, elements[index][keyPath: start] <= time else { return nil }
        return index
    }

    static func nearest<Element>(_ time: Double, in elements: [Element], at timestamp: KeyPath<Element, Double>) -> Int? {
        guard !elements.isEmpty, time.isFinite else { return nil }
        let next = lowerBound(elements.count) { elements[$0][keyPath: timestamp] < time }
        if next == 0 { return 0 }
        if next < elements.count, elements[next][keyPath: timestamp] - time < time - elements[next - 1][keyPath: timestamp] {
            return next
        }
        let last = next - 1
        let previous = elements[last][keyPath: timestamp]
        if last == 0 || elements[last - 1][keyPath: timestamp] < previous { return last }
        return lowerBound(last) { elements[$0][keyPath: timestamp] < previous }
    }
}

enum SubtitleStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case outline, yellow, shadow, pop, slide, sentence

    var id: Self { self }
    var label: String {
        switch self {
        case .outline: "Bold Outline"
        case .yellow: "Yellow Outline"
        case .shadow: "Shadow"
        case .pop: "Pop"
        case .slide: "Slide Up"
        case .sentence: "Sentence"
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
