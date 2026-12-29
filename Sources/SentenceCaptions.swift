import AppKit
import CoreImage
import CoreText

struct CaptionSentence: Sendable {
    struct Word: Sendable {
        let text: String
        let span: Span
        let width: CGFloat
        let punctuation: String?
    }

    let id = UUID()
    let lines: [[Word]]
    let span: Span

    static func active(in sentences: [Self], at time: Double) -> Self? {
        var low = 0, high = sentences.count
        while low < high {
            let mid = (low + high) / 2
            if sentences[mid].span.start <= time { low = mid + 1 } else { high = mid }
        }
        guard low > 0, time < sentences[low - 1].span.end else { return nil }
        return sentences[low - 1]
    }
}

struct SentenceLayout {
    let fontSize: CGFloat
    let lineHeight: CGFloat
    let lineLimit: Int
    let band: CGRect
    let spacing: CGFloat
    private let font: NSFont

    init(size: CGSize) {
        let wide = size.width > size.height
        fontSize = max(1, (wide ? size.height * 0.058 : size.width * 0.054).rounded(.up))
        lineLimit = wide ? 2 : 3
        lineHeight = ceil(fontSize * 1.32)
        spacing = ceil(fontSize * 0.28)
        font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        let edge = ceil(size.width * (wide ? 0.075 : 0.085))
        let bottom = ceil(size.height * (size.height >= size.width * 1.5 ? 0.18 : 0.075))
        band = CGRect(x: edge, y: bottom, width: max(1, size.width - edge * 2),
                      height: lineHeight * CGFloat(lineLimit) + ceil(fontSize * 0.65) * 2)
    }

    func line(_ text: String) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ]))
    }

    /// The start of each spoken word owns it, even if its end crosses a cut.
    func sentences(_ captions: some Sequence<Caption>, in clip: TimelineClip) -> [CaptionSentence] {
        var words: [CaptionSentence.Word] = []
        let offset = clip.start - clip.source.start
        for caption in captions where caption.recordingID == clip.recordingID
            && caption.span.end > clip.source.start && caption.span.start < clip.source.end {
            let pieces = caption.text.split(whereSeparator: \.isWhitespace)
            let length = caption.span.duration / Double(max(1, pieces.count))
            for (index, piece) in pieces.enumerated() {
                let start = caption.span.start + Double(index) * length
                guard start >= clip.source.start, start < clip.source.end else { continue }
                let punctuation = index == pieces.count - 1 ? caption.trailingPunctuation : ""
                let text = piece + (punctuation ?? "")
                let ink = CTLineGetBoundsWithOptions(line(String(text)), .useGlyphPathBounds)
                words.append(CaptionSentence.Word(text: String(text), span: Span(start: start + offset, end: min(clip.end, start + offset + length)),
                                                  width: min(textWidth, max(1, ceil(ink.width))), punctuation: punctuation))
            }
        }
        words.sort { $0.span.start < $1.span.start }
        var groups: [[CaptionSentence.Word]] = [], current: [CaptionSentence.Word] = []
        for word in words {
            if let last = current.last {
                let pause = word.span.start - last.span.end
                let terminal = last.punctuation?.contains { ".!?…".contains($0) } == true
                let oldBoundary = last.punctuation == nil && (pause >= 0.2499 || (pause >= 0.0999 && word.text.first?.isUppercase == true))
                if terminal || oldBoundary || pause >= 0.5999 {
                    groups.append(current)
                    current = []
                }
            }
            current.append(word)
        }
        if !current.isEmpty { groups.append(current) }
        let parts = groups.flatMap(wrapped)
        var result: [CaptionSentence] = [], spokenEnd = clip.start
        for (index, part) in parts.enumerated() {
            let first = part[0][0].span.start, last = part.last!.last!.span.end
            let start = max(spokenEnd, first - 0.13)
            let next = index + 1 < parts.count ? max(last, parts[index + 1][0][0].span.start - 0.13) : clip.end
            let end = min(next, last + 0.60, clip.end)
            if end > start { result.append(CaptionSentence(lines: part, span: Span(start: start, end: end))) }
            spokenEnd = max(last, end)
        }
        return result
    }

    private var textWidth: CGFloat { max(1, band.width - spacing * 2) }

    private func wrapped(_ words: [CaptionSentence.Word]) -> [[[CaptionSentence.Word]]] {
        var widths: [CGFloat] = [0]
        for word in words { widths.append(widths.last! + word.width + spacing) }
        func width(_ start: Int, _ end: Int) -> CGFloat { widths[end] - widths[start] - spacing }
        func breaks(from start: Int, to end: Int) -> [Int] {
            var boundaries = [start]
            for index in (start + 1)...end where width(boundaries.last!, index) > textWidth + 0.01 {
                boundaries.append(index - 1)
            }
            return boundaries + [end]
        }

        var result: [[[CaptionSentence.Word]]] = [], start = 0
        while start < words.count {
            var limit = start
            for _ in 0..<lineLimit {
                let first = limit
                while limit < words.count && width(first, limit + 1) <= textWidth + 0.01 { limit += 1 }
                if limit == words.count { break }
            }
            var end = limit
            if limit < words.count {
                let capacity = limit - start, remaining = words.count - start
                let count = (remaining + capacity - 1) / capacity
                let even = start + (remaining + count - 1) / count
                let tail = remaining >= 6 && capacity >= 3 ? 3 : 1
                let upper = min(limit, words.count - tail)
                end = min(upper, even)
                let lower = max(start + 3, end - max(2, capacity / 5))
                if lower <= upper,
                   let natural = (lower...upper).reversed().first(where: {
                       words[$0 - 1].punctuation?.contains(",") == true || words[$0].span.start - words[$0 - 1].span.end >= 0.10
                   }) {
                    end = natural
                }
            }
            var boundaries = breaks(from: start, to: end)
            func imbalance(_ a: Int, _ b: Int, _ c: Int) -> CGFloat {
                let left = width(a, b), right = width(b, c)
                let orphan = (b - a == 1 && left < textWidth * 0.35) || (c - b == 1 && right < textWidth * 0.35)
                return abs(left - right) + (orphan ? textWidth : 0)
            }
            if boundaries.count > 2 {
                for i in (1..<(boundaries.count - 1)).reversed() {
                    let a = boundaries[i - 1], c = boundaries[i + 1]
                    for split in (a + 1)..<c where max(width(a, split), width(split, c)) <= textWidth + 0.01 {
                        if imbalance(a, split, c) < imbalance(a, boundaries[i], c) { boundaries[i] = split }
                    }
                }
            }
            result.append(zip(boundaries, boundaries.dropFirst()).map { Array(words[$0..<$1]) })
            start = end
        }
        return result
    }
}

final class SentencePictures {
    private struct Word {
        let start: Double
        let crop: CGRect
    }

    private let dim: CIImage
    private let bright: CIImage
    private let lines: [[Word]]
    private let origin: CGPoint

    var cost: Int { Int(dim.extent.width * dim.extent.height) * 8 }

    init?(_ sentence: CaptionSentence, layout: SentenceLayout, context: CIContext, colorSpace: CGColorSpace) {
        let size = CGSize(width: layout.band.width, height: layout.band.height)
        guard let canvas = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                     space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let gap = layout.spacing, step = layout.lineHeight
        var rows: [[Word]] = []
        for (index, row) in sentence.lines.enumerated() {
            let middle = size.height / 2 + (CGFloat(sentence.lines.count - 1) / 2 - CGFloat(index)) * step
            let floorY = (middle - step / 2).rounded(.down)
            let width = row.reduce(0) { $0 + $1.width } + gap * CGFloat(row.count - 1)
            var x = (size.width - width) / 2, words: [Word] = []
            for word in row {
                let line = layout.line(word.text)
                let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                let squeeze = ink.width > word.width ? word.width / ink.width : 1
                let y = middle - layout.fontSize * 0.29
                canvas.saveGState()
                canvas.translateBy(x: x, y: y)
                canvas.scaleBy(x: squeeze, y: 1)
                canvas.textMatrix = .identity
                canvas.textPosition = CGPoint(x: ink.isEmpty ? 0 : -ink.minX, y: 0)
                CTLineDraw(line, canvas)
                canvas.restoreGState()
                let left = (x - gap / 2).rounded(), right = (x + word.width + gap / 2).rounded()
                words.append(Word(start: word.span.start, crop: CGRect(x: left, y: floorY, width: right - left, height: step)))
                x += word.width + gap
            }
            rows.append(words)
        }
        guard let glyphs = canvas.makeImage() else { return nil }
        let bright = CIImage(cgImage: glyphs), zero = CIVector(x: 0, y: 0, z: 0, w: 0)
        let shadow = bright.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": zero, "inputGVector": zero, "inputBVector": zero,
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.9),
        ]).applyingGaussianBlur(sigma: layout.fontSize * 0.08)
            .transformed(by: CGAffineTransform(translationX: 0, y: -layout.fontSize * 0.045))
        let low = Self.opacity(0.38, of: bright).composited(over: shadow)
        guard let lowImage = context.createCGImage(low, from: bright.extent, format: .RGBA8, colorSpace: colorSpace) else { return nil }
        origin = layout.band.origin
        dim = CIImage(cgImage: lowImage)
        self.bright = bright
        lines = rows
    }

    private static func opacity(_ value: Double, of image: CIImage) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: value)])
    }

    func image(at time: Double, during span: Span) -> CIImage {
        var image = dim
        for words in lines {
            let read = words.prefix { time >= $0.start + 0.12 }
            if let first = read.first, let last = read.last {
                image = bright.cropped(to: first.crop.union(last.crop)).composited(over: image)
            }
            for word in words.dropFirst(read.count).prefix(while: { $0.start < time }) {
                let phase = (time - word.start) / 0.12
                let eased = phase * phase * (3 - 2 * phase)
                image = Self.opacity(eased, of: bright.cropped(to: word.crop)).composited(over: image)
            }
        }
        let fade = min(1, (time - span.start) / 0.075, (span.end - time) / 0.075)
        if fade < 1 { image = Self.opacity(max(0, fade), of: image) }
        return image.transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
    }
}

final class SentencePictureCache {
    private let images = NSCache<NSUUID, SentencePictures>()
    private let lock = NSLock()

    init() {
        images.countLimit = 36
        images.totalCostLimit = 48 * 1024 * 1024
    }

    func picture(_ sentence: CaptionSentence, layout: SentenceLayout, context: CIContext, colorSpace: CGColorSpace) -> SentencePictures? {
        lock.lock()
        defer { lock.unlock() }
        let key = sentence.id as NSUUID
        if let cached = images.object(forKey: key) { return cached }
        guard let rendered = SentencePictures(sentence, layout: layout, context: context, colorSpace: colorSpace) else { return nil }
        images.setObject(rendered, forKey: key, cost: rendered.cost)
        return rendered
    }
}
