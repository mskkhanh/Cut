import AppKit
import CoreText

/// A ready-made look for the podcast.
enum PodcastTemplate: String, Codable, CaseIterable, Identifiable, Sendable {
    case plain, studio, rings, waves, dots, horizon, beam, lines, space, lake, tree, boat

    /// Podcasts with a look that Cut no longer has open with Studio.
    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .studio
    }

    var id: Self { self }
    var label: String { (photoName ?? rawValue).capitalized }

    var photoName: String? {
        switch self {
        case .waves: return "sea"
        case .lines: return "dune"
        case .plain: return nil
        default: return rawValue
        }
    }
}

struct PodcastLayout: Codable, Equatable, Sendable {
    static let scales = 0.5...2.0

    var template = PodcastTemplate.plain
    /// Nothing until the avatar is moved by hand.
    var position: CGPoint?
    /// Nothing until a size is chosen. The default follows the output shape.
    var scale: Double?
    var episode = ""
    var title = ""

    /// New podcasts carry over the template, position and episode.
    static var last: Self {
        get {
            var layout = UserDefaults.standard.data(forKey: "podcastLayout").flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
            layout.scale = nil
            layout.title = ""
            return layout
        }
        set {
            var layout = newValue
            layout.title = ""
            UserDefaults.standard.set(try? JSONEncoder().encode(layout), forKey: "podcastLayout")
        }
    }

    static func defaultScale(in size: CGSize) -> Double { size.width > size.height ? 0.7 : 1 }

    func effectiveScale(in size: CGSize) -> Double { scale ?? Self.defaultScale(in: size) }

    var hasText: Bool { !(episode + title).allSatisfy(\.isWhitespace) }

    var projectTitle: String? {
        let text = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.isEmpty ? nil : text
    }

    /// The default avatar center, measured from the top left, and its scale.
    private static func placement(in size: CGSize) -> (position: CGPoint, scale: Double) {
        if size.width > size.height { return (CGPoint(x: 0.77, y: 0.46), 1.5) }
        if size.height > size.width * 1.5 { return (CGPoint(x: 0.5, y: 0.58), 1.5) }
        if size.height > size.width * 1.2 { return (CGPoint(x: 0.5, y: 0.56), 1.1) }
        return (CGPoint(x: 0.5, y: 0.58), 0.85)
    }

    /// The avatar's radius. Its longest bars end at `reach`.
    func radius(in size: CGSize, sentence: SentenceLayout? = nil) -> CGFloat {
        let factor = min(2, max(0.3, Self.placement(in: size).scale * effectiveScale(in: size)))
        let usual = min(size.width, size.height) * 0.154 * factor
        guard let sentence else { return usual }
        let room = sentenceAreas(in: size, sentence: sentence).avatar
        let reach = (min(room.width, room.height) / 2).rounded(.down)
        return min(usual * 0.72, reach / 1.62)
    }

    static func reach(_ radius: CGFloat) -> CGFloat { (radius * 1.62).rounded(.up) }

    /// The square with the avatar and its bars, always inside the picture. Counted from the top left.
    func avatarArea(in size: CGSize, sentence: SentenceLayout? = nil) -> CGRect {
        let reach = Self.reach(radius(in: size, sentence: sentence))
        let room = sentence.map { sentenceAreas(in: size, sentence: $0).avatar } ?? CGRect(origin: .zero, size: size)
        let position = position ?? Self.placement(in: size).position
        var middle = CGPoint(x: position.x * size.width, y: position.y * size.height)
        if sentence != nil && self.position == nil { middle.y = room.midY }
        middle.x = min(max(room.minX + reach, middle.x), room.maxX - reach).rounded()
        middle.y = min(max(room.minY + reach, middle.y), room.maxY - reach).rounded()
        return CGRect(x: middle.x - reach, y: middle.y - reach, width: reach * 2, height: reach * 2)
    }

    private func sentenceAreas(in size: CGSize, sentence: SentenceLayout) -> (avatar: CGRect, text: CGRect) {
        let top = size.height - sentence.band.maxY
        let gap = max(1, (min(size.width, size.height) * 0.025).rounded())
        if size.width > size.height {
            let division = (size.width * 0.54).rounded()
            return (CGRect(x: division + gap, y: gap, width: max(0, size.width - division - 2 * gap), height: max(0, top - 2 * gap)),
                    CGRect(x: size.width * 0.07, y: gap, width: division - gap - size.width * 0.07, height: max(0, top - 2 * gap)))
        }
        // Phone apps cover the top of a tall picture with their own buttons.
        let edge = size.width * 0.08, start = size.height >= size.width * 1.5 ? (size.height * 0.07).rounded() : gap * 2
        let titleEnd = start + (top * 0.29).rounded() - gap * 2
        return (CGRect(x: gap, y: titleEnd + gap, width: max(0, size.width - 2 * gap), height: max(0, top - titleEnd - 2 * gap)),
                CGRect(x: edge, y: start, width: size.width - 2 * edge, height: max(0, titleEnd - start)))
    }

    /// Where captions fit, measured from the bottom left.
    func captionArea(in size: CGSize) -> CGRect {
        let wide = size.width > size.height
        let usual = size.height * (wide ? (hasText ? 0.07 : 0.18) : size.height > size.width ? 0.22 : 0.18)
        let line = size.width * 0.13, gap = size.width * 0.03
        let words = CGRect(x: size.width * (wide ? 0.31 : 0.2), y: size.height - usual - line,
                           width: size.width * (wide ? 0.38 : 0.6), height: line)
        let avatar = avatarArea(in: size)
        guard avatar.intersects(words) else { return CGRect(x: 0, y: usual, width: size.width, height: line) }
        if wide {
            // Beside the avatar, on the side with more room.
            let left = avatar.midX >= size.width / 2
            let x = left ? 0 : avatar.maxX
            return CGRect(x: x, y: usual, width: left ? avatar.minX : size.width - x, height: line)
        }
        let below = size.height - avatar.maxY - gap - line
        let bottom = below > gap * 0.8 ? below : min(size.height - avatar.minY + gap, size.height - line - gap)
        return CGRect(x: 0, y: bottom, width: size.width, height: line)
    }

    /// Text is beside the avatar in a wide picture, and above or below it in the others.
    func textArea(in size: CGSize, sentence: SentenceLayout? = nil) -> CGRect {
        if let sentence { return sentenceAreas(in: size, sentence: sentence).text }
        let avatar = avatarArea(in: size)
        if size.width > size.height {
            let edge = size.width * 0.07, gap = size.width * 0.035, least = size.width * 0.3
            let onLeft = avatar.midX >= size.width / 2
            let width = max(least, (onLeft ? avatar.minX - gap : size.width - avatar.maxX - gap) - edge)
            return CGRect(x: onLeft ? edge : size.width - edge - width, y: size.height * 0.16,
                          width: width, height: size.height * 0.53)
        }
        let edge = size.width * 0.08, top = size.height * 0.08, gap = size.height * 0.02
        // A caption between the words and the avatar needs its own room.
        let caption = captionArea(in: size), captionTop = size.height - caption.maxY
        let above = min(avatar.minY, captionTop) - gap - top
        if above > size.height * 0.14 {
            return CGRect(x: edge, y: top, width: size.width - edge * 2, height: min(above, size.height * 0.32))
        }
        func room(from avatarTop: CGFloat, to avatarBottom: CGFloat) -> CGRect {
            let blocks = [(avatarTop, avatarBottom), (captionTop, size.height - caption.minY)].sorted { $0.0 < $1.0 }
            var start = top, best = CGRect.zero
            for (upper, lower) in blocks + [(size.height * 0.95 + gap, size.height)] {
                let height = min(upper - gap, size.height * 0.95) - start
                if height > best.height { best = CGRect(x: edge, y: start, width: size.width - edge * 2, height: height) }
                start = max(start, lower + gap)
            }
            return best
        }
        let free = room(from: avatar.minY, to: avatar.maxY)
        if free.height > size.height * 0.05 { return free }
        // A very large avatar can use nearly the whole square once its bars are included.
        let circle = radius(in: size) * 1.2
        return room(from: avatar.midY - circle, to: avatar.midY + circle)
    }

    // MARK: Drawing. The canvas counts from the bottom left.

    /// A small microphone. `box` is as high as the microphone.
    private static func drawMicrophone(in canvas: CGContext, box: CGRect, color: CGColor) {
        let unit = box.height / 20, middle = box.midX
        canvas.saveGState()
        canvas.setFillColor(color)
        canvas.setStrokeColor(color)
        canvas.setLineWidth(unit * 1.7)
        canvas.setLineCap(.round)
        canvas.addPath(CGPath(roundedRect: CGRect(x: middle - unit * 3.1, y: box.minY + unit * 8.2, width: unit * 6.2, height: unit * 11.8),
                              cornerWidth: unit * 3.1, cornerHeight: unit * 3.1, transform: nil))
        canvas.fillPath()
        let holder = CGPoint(x: middle, y: box.minY + unit * 10.2)
        canvas.move(to: CGPoint(x: middle - unit * 5.8, y: holder.y + unit * 1.4))
        canvas.addLine(to: CGPoint(x: middle - unit * 5.8, y: holder.y))
        canvas.addArc(center: holder, radius: unit * 5.8, startAngle: .pi, endAngle: 0, clockwise: false)
        canvas.addLine(to: CGPoint(x: middle + unit * 5.8, y: holder.y + unit * 1.4))
        canvas.move(to: CGPoint(x: middle, y: holder.y - unit * 5.8))
        canvas.addLine(to: CGPoint(x: middle, y: box.minY + unit * 0.9))
        canvas.move(to: CGPoint(x: middle - unit * 3.4, y: box.minY + unit * 0.9))
        canvas.addLine(to: CGPoint(x: middle + unit * 3.4, y: box.minY + unit * 0.9))
        canvas.strokePath()
        canvas.restoreGState()
    }

    /// Without words the microphone is in the first corner that the avatar leaves free.
    private func drawCornerMicrophone(in canvas: CGContext, size: CGSize, picture: CGImage?) {
        let side = min(size.width, size.height), height = side * 0.062, edge = side * 0.06
        let avatar = avatarArea(in: size)
        let corners = [(false, false), (true, false), (false, true), (true, true)].map { right, low in
            CGRect(x: right ? size.width - edge - height * 0.7 : edge, y: low ? size.height - edge - height : edge,
                   width: height * 0.7, height: height)
        }
        let spot = corners.first { corner in
            let x = min(max(corner.minX, avatar.midX), corner.maxX), y = min(max(corner.minY, avatar.midY), corner.maxY)
            return hypot(x - avatar.midX, y - avatar.midY) > avatar.width / 2
        } ?? corners[0]
        canvas.saveGState()
        if picture != nil { canvas.setShadow(offset: .zero, blur: height * 0.5, color: CGColor(gray: 0, alpha: 0.9)) }
        Self.drawMicrophone(in: canvas, box: CGRect(x: spot.minX, y: size.height - spot.maxY, width: spot.width, height: spot.height),
                            color: CGColor(gray: picture == nil ? 0.78 : 1, alpha: 1))
        canvas.restoreGState()
    }

    func drawText(in canvas: CGContext, size: CGSize, picture: CGImage?, sentence: SentenceLayout? = nil) {
        let wide = size.width > size.height
        if wide && !hasText && sentence == nil { return drawCornerMicrophone(in: canvas, size: size, picture: picture) }
        let area = textArea(in: size, sentence: sentence)
        guard area.height > 2 else { return }
        if picture != nil && hasText {
            // The words stay readable on any picture.
            let shade = CGGradient(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colorComponents: [0, 0, 0, 0.78, 0, 0, 0, 0],
                                   locations: [0, 1], count: 2)!
            let fromLeft = area.midX < size.width / 2, fromTop = area.midY < size.height / 2
            let start = wide ? CGPoint(x: fromLeft ? 0 : size.width, y: 0) : CGPoint(x: 0, y: fromTop ? size.height : 0)
            let end = wide ? CGPoint(x: fromLeft ? area.maxX * 1.1 : area.minX * 0.9, y: 0)
                : CGPoint(x: 0, y: fromTop ? size.height - area.maxY * 1.15 : size.height - area.minY * 0.9)
            canvas.drawLinearGradient(shade, start: start, end: end, options: [])
        }
        let titleColor = CGColor(gray: 1, alpha: 1), episodeColor = CGColor(gray: picture == nil ? 0.72 : 0.88, alpha: 1)

        // The title gets smaller until all of it fits.
        let episode = (wide && sentence == nil ? episode.trimmingCharacters(in: .whitespacesAndNewlines)
                            : episode.split(whereSeparator: \.isWhitespace).joined(separator: " ")).uppercased()
        let scale = sentence == nil ? 1.0 : 0.72
        var height = (wide ? size.height * 0.118 : size.width * 0.098) * scale
        var text = NSAttributedString(), frame = CGSize.zero, small: CGFloat = 0
        while true {
            small = max(height * 0.36, sentence == nil && wide ? size.width * 0.016 : min(size.width * 0.016 * scale, area.height * 0.2))
            if (!wide || sentence != nil) && !episode.isEmpty {
                let width = (episode as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: small, weight: .medium),
                                                                       .kern: small * 0.12]).width + small * Self.microphone
                small *= min(1, (area.width - 1) / width)
            }
            text = words(episode: episode, titleSize: height, episodeSize: small,
                         titleColor: titleColor, episodeColor: episodeColor)
            let setter = CTFramesetterCreateWithAttributedString(text)
            frame = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil, CGSize(width: area.width, height: .greatestFiniteMagnitude), nil)
            let font = NSFont.systemFont(ofSize: height, weight: .medium)
            let widest = title.split(whereSeparator: \.isWhitespace).map { (String($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            if frame.height <= area.height && widest <= area.width { break }
            if wide && sentence == nil && height < size.width * 0.012 { break }
            if height < 1 { return }
            height *= 0.94
        }
        if !wide, let newline = text.string.utf16.firstIndex(of: 10) {
            let start = text.string.utf16.distance(from: text.string.utf16.startIndex, to: newline) + 1
            let balanced = NSMutableAttributedString(attributedString: text.attributedSubstring(from: NSRange(location: 0, length: start)))
            balanced.append(Self.balancedTitle(text.attributedSubstring(from: NSRange(location: start, length: text.length - start)), width: area.width))
            text = balanced
        }
        let top = wide ? area.midY - frame.height / 2 : area.minY
        let box = CGRect(x: area.minX, y: size.height - max(area.minY, top) - ceil(frame.height) - 2, width: area.width, height: ceil(frame.height) + 2)
        canvas.saveGState()
        if sentence != nil {
            canvas.clip(to: CGRect(x: area.minX, y: size.height - area.maxY, width: area.width, height: area.height))
        }
        if picture != nil && !hasText { canvas.setShadow(offset: .zero, blur: small * 0.7, color: CGColor(gray: 0, alpha: 0.9)) }
        canvas.textMatrix = .identity
        let lines = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(text), CFRange(), CGPath(rect: box, transform: nil), nil)
        let tall = small * Self.microphone, letters = NSFont.systemFont(ofSize: small, weight: .medium).capHeight
        if wide {
            CTFrameDraw(lines, canvas)
            var baseline = CGPoint.zero
            CTFrameGetLineOrigins(lines, CFRange(location: 0, length: 1), &baseline)
            Self.drawMicrophone(in: canvas, box: CGRect(x: box.minX, y: box.minY + baseline.y + (letters - tall) / 2, width: tall * 0.7, height: tall),
                                color: episodeColor)
        } else if let linesArray = CTFrameGetLines(lines) as? [CTLine], !linesArray.isEmpty {
            var origins = [CGPoint](repeating: .zero, count: linesArray.count)
            CTFrameGetLineOrigins(lines, CFRange(), &origins)
            let gap = tall * 0.22, halfMicrophone = tall * (5.8 + 0.85) / 20
            for (index, line) in linesArray.enumerated() {
                // Glyph bounds exclude the trailing kern and any whitespace at a line break.
                let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds), y = box.minY + origins[index].y
                var x = box.midX
                if index == 0 {
                    let middle = episode.isEmpty || ink.isEmpty ? x : x - (ink.width + gap) / 2
                    Self.drawMicrophone(in: canvas, box: CGRect(x: middle - tall * 0.35, y: y + (letters - tall) / 2, width: tall * 0.7, height: tall),
                                        color: episodeColor)
                    if episode.isEmpty { continue }
                    x += halfMicrophone + gap / 2
                }
                if ink.isEmpty { continue }
                canvas.textPosition = CGPoint(x: x - ink.midX, y: y)
                CTLineDraw(line, canvas)
            }
        }
        canvas.restoreGState()
    }

    /// The height of the microphone compared with the episode line.
    private static let microphone: CGFloat = 1.35

    private func words(episode: String, titleSize: CGFloat, episodeSize: CGFloat, titleColor: CGColor, episodeColor: CGColor) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        func add(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: CGColor, spacing: CGFloat, after: CGFloat, indent: CGFloat = 0) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = after
            paragraph.firstLineHeadIndent = indent
            paragraph.headIndent = indent
            paragraph.lineHeightMultiple = 1.02
            result.append(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: weight), .kern: spacing, .paragraphStyle: paragraph,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            ]))
        }
        // Without an episode the first line has only the microphone.
        add((episode.isEmpty ? "\u{00A0}" : episode) + (title.isEmpty ? "" : "\n"), episodeSize, .medium, episodeColor,
            spacing: episodeSize * 0.12, after: titleSize * 0.28, indent: episodeSize * Self.microphone)
        if !title.isEmpty { add(title, titleSize, .medium, titleColor, spacing: -titleSize * 0.012, after: 0) }
        return result
    }

    /// Even out the last two lines of a title that wraps automatically.
    private static func balancedTitle(_ text: NSAttributedString, width: CGFloat) -> NSAttributedString {
        guard !text.string.contains(where: \.isNewline) else { return text }
        let setter = CTTypesetterCreateWithAttributedString(text), string = text.string as NSString
        var previous = 0, start = 0, end = 0
        while end < text.length {
            previous = start
            start = end
            let count = CTTypesetterSuggestLineBreak(setter, start, width)
            guard count > 0 else { return text }
            end += count
        }
        guard start > previous else { return text }
        func advance(from start: Int, to end: Int) -> CGFloat {
            let line = CTTypesetterCreateLine(setter, CFRange(location: start, length: end - start))
            return CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
        }
        var difference = abs(advance(from: previous, to: start) - advance(from: start, to: end)), split: Int?
        for index in (previous + 1)..<(end - 1) where string.character(at: index) == 32 {
            let left = advance(from: previous, to: index), right = advance(from: index + 1, to: end)
            if max(left, right) < width - 1 && abs(left - right) < difference {
                difference = abs(left - right)
                split = index
            }
        }
        guard let split else { return text }
        let balanced = NSMutableAttributedString(attributedString: text)
        balanced.replaceCharacters(in: NSRange(location: split, length: 1), with: "\n")
        return balanced
    }
}

extension PodcastLayout {
    private enum CodingKeys: String, CodingKey {
        case template, position, scale = "avatarScale", episode, title
    }

    private enum LegacyKey: String, CodingKey { case scale }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        template = try values.decode(PodcastTemplate.self, forKey: .template)
        position = try values.decodeIfPresent(CGPoint.self, forKey: .position)
        episode = try values.decode(String.self, forKey: .episode)
        title = try values.decode(String.self, forKey: .title)
        if values.contains(.scale) {
            scale = try values.decodeIfPresent(Double.self, forKey: .scale)
        } else {
            let old = try decoder.container(keyedBy: LegacyKey.self).decodeIfPresent(Double.self, forKey: .scale)
            scale = old == 1 ? nil : old
        }
    }
}
