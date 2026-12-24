import AppKit
import CoreText

/// A ready-made look: the background, where the avatar starts, and the colors.
enum PodcastTemplate: String, Codable, CaseIterable, Identifiable, Sendable {
    case plain, studio, rings, waves, paper

    var id: Self { self }
    var label: String { rawValue.capitalized }

    /// The middle of the avatar as a part of the width and of the height from the top, and its size.
    /// Without a position the avatar is in the bottom right corner.
    func placement(in size: CGSize) -> (position: CGPoint?, scale: Double) {
        let wide = size.width > size.height, tall = size.height > size.width * 1.2
        switch self {
        case .plain, .waves: return (nil, 1)
        case .rings where wide: return (CGPoint(x: 0.24, y: 0.46), 1.4)
        case .studio where wide, .paper where wide: return (CGPoint(x: 0.77, y: 0.46), 1.5)
        case .studio, .rings, .paper:
            // Room for the words above and for a caption below.
            return tall ? (size.height > size.width * 1.5 ? (CGPoint(x: 0.5, y: 0.58), 1.5) : (CGPoint(x: 0.5, y: 0.56), 1.1))
                : (CGPoint(x: 0.5, y: 0.58), 0.85)
        }
    }
}

struct PodcastLayout: Codable, Equatable, Sendable {
    static let scales = 0.5...2.0

    var template = PodcastTemplate.plain
    /// Nothing until the avatar is moved by hand.
    var position: CGPoint?
    var scale = 1.0
    var episode = ""
    var title = ""

    /// New podcasts start with the last look, but with their own title.
    static var last: Self {
        get {
            UserDefaults.standard.data(forKey: "podcastLayout").flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
        }
        set {
            var layout = newValue
            layout.title = ""
            UserDefaults.standard.set(try? JSONEncoder().encode(layout), forKey: "podcastLayout")
        }
    }

    var hasText: Bool { !(episode + title).allSatisfy(\.isWhitespace) }

    /// The avatar's radius. Its longest bars end at `reach`.
    func radius(in size: CGSize) -> CGFloat {
        let factor = min(2, max(0.3, template.placement(in: size).scale * scale))
        return min(size.width, size.height) * 0.154 * factor
    }

    static func reach(_ radius: CGFloat) -> CGFloat { (radius * 1.62).rounded(.up) }

    /// The square with the avatar and its bars, always inside the picture. Counted from the top left.
    func avatarArea(in size: CGSize) -> CGRect {
        let reach = Self.reach(radius(in: size)), margin = (min(size.width, size.height) * 0.035).rounded()
        var middle = CGPoint(x: size.width - margin - reach, y: size.height - margin - reach)
        if let position = position ?? template.placement(in: size).position {
            middle = CGPoint(x: position.x * size.width, y: position.y * size.height)
        }
        middle.x = min(max(reach, middle.x), size.width - reach).rounded()
        middle.y = min(max(reach, middle.y), size.height - reach).rounded()
        return CGRect(x: middle.x - reach, y: middle.y - reach, width: reach * 2, height: reach * 2)
    }

    /// Where captions are, clear of the avatar: the middle, and the bottom counted from the bottom.
    func captionPlace(in size: CGSize) -> CGPoint {
        let wide = size.width > size.height
        let usual = size.height * (wide ? (hasText ? 0.07 : 0.18) : size.height > size.width ? 0.22 : 0.18)
        let line = size.width * 0.13, gap = size.width * 0.03
        let words = CGRect(x: size.width * (wide ? 0.31 : 0.2), y: size.height - usual - line,
                           width: size.width * (wide ? 0.38 : 0.6), height: line)
        let avatar = avatarArea(in: size)
        guard avatar.intersects(words) else { return CGPoint(x: size.width / 2, y: usual) }
        if wide {
            // Beside the avatar, on the side with more room.
            return CGPoint(x: avatar.midX >= size.width / 2 ? avatar.minX / 2 : (avatar.maxX + size.width) / 2, y: usual)
        }
        let below = size.height - avatar.maxY - gap - line
        return CGPoint(x: size.width / 2, y: below > gap * 0.8 ? below : min(size.height - avatar.minY + gap, size.height - line - gap))
    }

    /// Text is beside the avatar in a wide picture, and above or below it in the others.
    private func textArea(in size: CGSize) -> CGRect {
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
        let captionTop = size.height - captionPlace(in: size).y - size.width * 0.13
        let above = min(avatar.minY, captionTop) - gap - top
        if above > size.height * 0.14 {
            return CGRect(x: edge, y: top, width: size.width - edge * 2, height: min(above, size.height * 0.32))
        }
        let start = min(avatar.maxY + gap, size.height * 0.75)
        return CGRect(x: edge, y: start, width: size.width - edge * 2, height: size.height * 0.95 - start)
    }

    // MARK: Drawing. The canvas counts from the bottom left.

    func drawBackground(in canvas: CGContext, size: CGSize) {
        let area = avatarArea(in: size), radius = radius(in: size), side = min(size.width, size.height)
        let center = CGPoint(x: area.midX, y: size.height - area.midY)
        func ring(_ radius: CGFloat) -> CGRect {
            CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        }
        switch template {
        case .plain:
            break
        case .studio:
            Self.glow(canvas, at: center, radius: side * 1.15, alpha: 0.24)
        case .rings:
            canvas.setLineWidth(max(1, side * 0.0014))
            for index in 0..<16 {
                let distance = radius * (1.85 + 0.42 * CGFloat(index))
                canvas.setStrokeColor(CGColor(gray: 1, alpha: 0.26 * pow(0.86, CGFloat(index))))
                canvas.strokeEllipse(in: ring(distance))
                // One small dot on every second ring.
                guard index.isMultiple(of: 2) else { continue }
                let angle = 0.7 + CGFloat(index) * 1.9, dot = side * 0.006
                canvas.setFillColor(CGColor(gray: 1, alpha: 0.5 * pow(0.9, CGFloat(index))))
                canvas.fillEllipse(in: CGRect(x: center.x + cos(angle) * distance - dot, y: center.y + sin(angle) * distance - dot,
                                              width: dot * 2, height: dot * 2))
            }
        case .waves:
            canvas.setLineWidth(max(1, side * 0.0016))
            for line in 0..<18 {
                let part = CGFloat(line) / 17
                canvas.setStrokeColor(CGColor(gray: 1, alpha: 0.07 + 0.25 * sin(part * .pi)))
                for step in 0...160 {
                    let x = CGFloat(step) / 160
                    let height = sin(x * 5.2 + part * 2.4) * 0.09 + sin(x * 9.5 - part * 3.1) * 0.035
                    let point = CGPoint(x: x * size.width, y: size.height * (0.08 + part * 0.2) + height * side)
                    if step == 0 { canvas.move(to: point) } else { canvas.addLine(to: point) }
                }
                canvas.strokePath()
            }
        case .paper:
            canvas.setFillColor(CGColor(srgbRed: 0.957, green: 0.937, blue: 0.898, alpha: 1))
            canvas.fill(CGRect(origin: .zero, size: size))
            canvas.setFillColor(CGColor(srgbRed: 0.937, green: 0.757, blue: 0.369, alpha: 1))
            canvas.fillEllipse(in: ring(radius * 1.72))
        }
    }

    /// Dark letters and bars are only for the light paper.
    func usesInk(over picture: CGImage?) -> Bool { template == .paper && picture == nil }

    func drawText(in canvas: CGContext, size: CGSize, picture: CGImage?) {
        guard hasText else { return }
        let area = textArea(in: size), wide = size.width > size.height
        if picture != nil {
            // The words stay readable on any picture.
            let shade = CGGradient(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colorComponents: [0, 0, 0, 0.78, 0, 0, 0, 0],
                                   locations: [0, 1], count: 2)!
            let fromLeft = area.midX < size.width / 2, fromTop = area.midY < size.height / 2
            let start = wide ? CGPoint(x: fromLeft ? 0 : size.width, y: 0) : CGPoint(x: 0, y: fromTop ? size.height : 0)
            let end = wide ? CGPoint(x: fromLeft ? area.maxX * 1.1 : area.minX * 0.9, y: 0)
                : CGPoint(x: 0, y: fromTop ? size.height - area.maxY * 1.15 : size.height - area.minY * 0.9)
            canvas.drawLinearGradient(shade, start: start, end: end, options: [])
        }
        let ink = usesInk(over: picture)
        let titleColor = ink ? CGColor(gray: 0.11, alpha: 1) : CGColor(gray: 1, alpha: 1)
        let episodeColor = ink ? CGColor(srgbRed: 0.55, green: 0.35, blue: 0.06, alpha: 1) : CGColor(gray: picture == nil ? 0.72 : 0.88, alpha: 1)

        // The title gets smaller until all of it fits.
        var height = (wide ? size.height * 0.105 : size.width * 0.098)
        var text = NSAttributedString(), frame = CGSize.zero
        while true {
            text = words(titleSize: height, episodeSize: max(height * 0.36, size.width * 0.016),
                         titleColor: titleColor, episodeColor: episodeColor)
            let setter = CTFramesetterCreateWithAttributedString(text)
            frame = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil, CGSize(width: area.width, height: .greatestFiniteMagnitude), nil)
            let font = NSFont.systemFont(ofSize: height, weight: .bold)
            let widest = title.split(whereSeparator: \.isWhitespace).map { (String($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            if (frame.height <= area.height && widest <= area.width) || height < size.width * 0.012 { break }
            height *= 0.94
        }
        let top = wide ? area.midY - frame.height / 2 : area.minY
        let box = CGRect(x: area.minX, y: size.height - max(area.minY, top) - ceil(frame.height) - 2, width: area.width, height: ceil(frame.height) + 2)
        canvas.saveGState()
        canvas.textMatrix = .identity
        CTFrameDraw(CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(text), CFRange(), CGPath(rect: box, transform: nil), nil), canvas)
        canvas.restoreGState()
    }

    private func words(titleSize: CGFloat, episodeSize: CGFloat, titleColor: CGColor, episodeColor: CGColor) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let episode = episode.trimmingCharacters(in: .whitespacesAndNewlines), title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        func add(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: CGColor, spacing: CGFloat, after: CGFloat) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = after
            paragraph.lineHeightMultiple = 1.02
            result.append(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: weight), .kern: spacing, .paragraphStyle: paragraph,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            ]))
        }
        if !episode.isEmpty {
            add(episode.uppercased() + (title.isEmpty ? "" : "\n"), episodeSize, .semibold, episodeColor,
                spacing: episodeSize * 0.12, after: titleSize * 0.28)
        }
        if !title.isEmpty { add(title, titleSize, .bold, titleColor, spacing: -titleSize * 0.012, after: 0) }
        return result
    }

    private static func glow(_ canvas: CGContext, at center: CGPoint, radius: CGFloat, alpha: CGFloat) {
        let light = CGGradient(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                               colorComponents: [1, 1, 1, alpha, 1, 1, 1, alpha * 0.35, 1, 1, 1, 0], locations: [0, 0.5, 1], count: 3)!
        canvas.drawRadialGradient(light, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }
}
