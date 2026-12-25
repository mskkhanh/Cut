import AppKit
import SwiftUI

/// Owns viewport notifications outside SwiftUI's state graph.
@MainActor
final class TimelineViewport {
    weak var scrollView: TimelineScrollView?
    private let strips = NSHashTable<TimelineStripView>.weakObjects()

    var visible: CGRect { scrollView?.documentVisibleRect ?? .zero }

    func add(_ strip: TimelineStripView) {
        strips.add(strip)
        strip.updateViewport(visible)
    }

    func viewportChanged() {
        let rect = visible
        for strip in strips.allObjects { strip.updateViewport(rect) }
    }

    func reveal(_ x: Double) {
        let rect = visible
        guard x < rect.minX + 5 || x > rect.maxX - 5 else { return }
        scrollView?.scroll(to: x - rect.width / 2)
    }
}

@MainActor
struct TimelineScroller<Content: View>: NSViewRepresentable {
    let viewport: TimelineViewport
    let size: CGSize
    let zoomed: Bool
    let magnify: (Double, Bool) -> Void
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> TimelineScrollView {
        let view = TimelineScrollView()
        view.drawsBackground = false
        view.autohidesScrollers = true
        view.scrollerStyle = .overlay
        view.horizontalScrollElasticity = .none
        view.verticalScrollElasticity = .none
        view.horizontalLineScroll = 20
        view.contentView.postsBoundsChangedNotifications = true
        view.documentView = NSHostingView(rootView: content())
        view.viewport = viewport
        viewport.scrollView = view
        return view
    }

    func updateNSView(_ view: TimelineScrollView, context: Context) {
        guard let host = view.documentView as? NSHostingView<Content> else { return }
        view.magnify = magnify
        if view.hasHorizontalScroller != zoomed { view.hasHorizontalScroller = zoomed }
        host.sizingOptions = []
        host.rootView = content()
        if host.frame.size != size {
            host.setFrameSize(size)
            view.scroll(to: view.contentView.bounds.minX)
        }
        viewport.viewportChanged()
    }
}

@MainActor
final class TimelineScrollView: NSScrollView {
    weak var viewport: TimelineViewport?
    var magnify: ((Double, Bool) -> Void)?
    private var wheelMonitor: Any?

    override init(frame: NSRect) {
        super.init(frame: frame)
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
            name: NSView.boundsDidChangeNotification, object: contentView)
        addGestureRecognizer(NSMagnificationGestureRecognizer(target: self, action: #selector(pinched(_:))))
    }

    required init?(coder: NSCoder) { nil }

    deinit { if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        wheelMonitor = nil
        guard window != nil else { return }
        // Handle a mouse wheel before a nested lane's vertical scroll view sees it.
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.scrollMouseWheel(event) == true }
            return handled ? nil : event
        }
    }

    @objc private func boundsChanged() { viewport?.viewportChanged() }

    @objc private func pinched(_ gesture: NSMagnificationGestureRecognizer) {
        switch gesture.state {
        case .began, .changed: magnify?(1 + gesture.magnification, false)
        case .ended: magnify?(1 + gesture.magnification, true)
        case .cancelled, .failed: magnify?(1, false)
        default: break
        }
    }

    func scroll(to x: CGFloat) {
        let rect = contentView.bounds
        let maximum = max(0, (documentView?.frame.width ?? 0) - rect.width)
        let target = min(maximum, max(0, x))
        guard target != rect.minX else { return }
        contentView.scroll(to: CGPoint(x: target, y: rect.minY))
        reflectScrolledClipView(contentView)
    }

    private func scrollMouseWheel(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.attachedSheet == nil,
              !event.hasPreciseScrollingDeltas,
              event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty,
              event.scrollingDeltaX == 0, event.scrollingDeltaY != 0,
              (documentView?.frame.width ?? 0) > contentView.bounds.width,
              visibleRect.contains(convert(event.locationInWindow, from: nil)) else { return false }
        scroll(to: contentView.bounds.minX - event.scrollingDeltaY * horizontalLineScroll)
        return true
    }
}

struct TrackDrag {
    let block: VideoBlock
    let title: String
    let location: CGPoint
    let target: Double?
}

@MainActor
struct TimelineStrip: NSViewRepresentable {
    enum Content {
        case ruler(duration: Double)
        case video(Video)
    }

    struct Video {
        let timeline: CutTimeline?
        let title: String
        let recordingTitles: [UUID: String]
        let pictures: [TimelineThumbnail]
        let recordingPictures: [UUID: [TimelineThumbnail]]
        let selection: EditorModel.TimelineSelection?
        let showTitles: Bool
        let busy: Bool
        let canCombine: Bool
        let select: (VideoSegment) -> Void
        let move: (VideoSegment, Double) -> Void
        let combine: () -> Void
        let separate: (VideoSegment) -> Void
        let drag: (TrackDrag?) -> Void

        func title(of block: VideoBlock) -> String {
            block.recordingID.flatMap { recordingTitles[$0] } ?? title
        }

        func picture(at time: Double) -> CGImage? {
            guard let clip = timeline?.clip(at: time) else { return nil }
            let sourceTime = clip.source.start + (time - clip.start)
            let thumbnails = clip.recordingID.map { recordingPictures[$0, default: []] } ?? pictures
            return TimelineLookup.nearest(sourceTime, in: thumbnails, at: \.time).map { thumbnails[$0].image }
        }
    }

    let viewport: TimelineViewport
    let width: Double
    let height: Double
    let inset: Double
    let scale: Double
    let content: Content

    func makeNSView(context: Context) -> TimelineStripView {
        let view = TimelineStripView()
        viewport.add(view)
        return view
    }

    func updateNSView(_ view: TimelineStripView, context: Context) {
        view.configure(self)
    }
}

/// The wide host never draws. Its child covers the viewport and a small overscan.
@MainActor
final class TimelineStripView: NSView {
    private let drawing = TimelineStripDrawing()

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawing.wantsLayer = true
        drawing.layerContentsRedrawPolicy = .onSetNeedsDisplay
        addSubview(drawing)
    }

    required init?(coder: NSCoder) { nil }

    func configure(_ strip: TimelineStrip) {
        drawing.strip = strip
        updateViewport(strip.viewport.visible, force: true)
    }

    func updateViewport(_ visible: CGRect, force: Bool = false) {
        guard let strip = drawing.strip else { return }
        drawing.visible = visible.offsetBy(dx: -strip.inset, dy: 0)
        let left = max(0, min(strip.width, drawing.visible.minX))
        let right = max(left, min(strip.width, drawing.visible.maxX))
        let old = drawing.frame
        // A wider margin draws a little more each time, but far less often while scrolling.
        let overscan = max(64, visible.width / 3)
        if force || left < old.minX || right > old.maxX || old.width > visible.width + 2 * overscan + 2 {
            let minX = max(0, floor(left - overscan))
            let maxX = min(strip.width, ceil(right + overscan))
            drawing.frame = CGRect(x: minX, y: 0, width: maxX - minX, height: strip.height)
            if old.size != drawing.frame.size { drawing.registerToolTip() }
            drawing.needsDisplay = true
        }
    }
}

@MainActor
private final class TimelineStripDrawing: NSView, NSViewToolTipOwner {
    var strip: TimelineStrip?
    var visible = CGRect.zero
    private var pressed: (block: VideoBlock, location: CGPoint)?
    private var activeDrag: TrackDrag?
    private var menuBlock: VideoBlock?
    private var toolTipTag: NSView.ToolTipTag?
    private var accessibilityClips: [VideoSegment: TimelineClipAccessibility] = [:]
    private lazy var combinedMark = NSImage(systemSymbolName: "square.on.square", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 8, weight: .semibold).applying(.init(paletteColors: [.white])))
    override var isFlipped: Bool { true }

    /// Thumbnails need no more than 8 bits. The wide color default is several times slower to fill.
    override func makeBackingLayer() -> CALayer {
        let layer = super.makeBackingLayer()
        layer.contentsFormat = .RGBA8Uint
        return layer
    }

    func registerToolTip() {
        if let toolTipTag { removeToolTip(toolTipTag) }
        toolTipTag = video == nil ? nil : addToolTip(bounds, owner: self, userData: nil)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if case .ruler = strip?.content { return nil }
        return super.hitTest(point)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let strip, let context = NSGraphicsContext.current?.cgContext else { return }
        let left = frame.minX
        context.saveGState()
        context.translateBy(x: -left, y: 0)
        let region = dirtyRect.offsetBy(dx: left, dy: 0)
        switch strip.content {
        case .ruler(let duration):
            drawRuler(strip, duration: duration, region: region, in: context)
        case .video(let video):
            drawVideo(strip, video: video, region: region, in: context)
        }
        context.restoreGState()
    }

    private func drawRuler(_ strip: TimelineStrip, duration: Double, region: CGRect, in context: CGContext) {
        let baseline = strip.height - 0.5
        context.setStrokeColor(NSColor.secondaryLabelColor.withAlphaComponent(0.5).cgColor)
        context.move(to: CGPoint(x: region.minX, y: baseline))
        context.addLine(to: CGPoint(x: region.maxX, y: baseline))
        guard duration > 0 else { context.strokePath(); return }
        let intervals: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1_800, 3_600]
        let major = intervals.first { $0 * strip.scale >= 70 } ?? max(3_600, duration / 6)
        let spacing = major * strip.scale / 5
        let first = max(0, Int(floor((region.minX - 60) / spacing)))
        let last = min(Int(strip.width / spacing), Int(ceil(region.maxX / spacing)))
        if first <= last {
            for tick in first...last {
                let x = Double(tick) * spacing
                let majorTick = tick.isMultiple(of: 5)
                context.move(to: CGPoint(x: x, y: strip.height - (majorTick ? 8 : 4)))
                context.addLine(to: CGPoint(x: x, y: strip.height))
                if majorTick, x + 32 < strip.width {
                    let text = cutClock(Double(tick) * major / 5)
                    (text as NSString).draw(at: CGPoint(x: x + 3, y: 0), withAttributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
                        .foregroundColor: NSColor.secondaryLabelColor
                    ])
                }
            }
        }
        context.strokePath()
    }

    private func drawVideo(_ strip: TimelineStrip, video: TimelineStrip.Video, region: CGRect, in context: CGContext) {
        let background = CGRect(x: 0, y: 0, width: strip.width, height: strip.height)
        NSColor.labelColor.withAlphaComponent(0.045).setFill()
        NSBezierPath(roundedRect: background, xRadius: 6, yRadius: 6).fill()
        guard let timeline = video.timeline else { return }
        let blocks = timeline.blocks
        let range = TimelineLookup.visible(blocks, from: (region.minX - 1) / strip.scale,
                                           to: region.maxX / strip.scale, start: \.start, end: \.end)
        let pixel = 1 / (window?.backingScaleFactor ?? 2)
        for index in range {
            let block = blocks[index]
            let rect = tile(block, in: strip)
            let selected = video.selection == .video(block.segment)
            let title = video.showTitles && rect.width >= 39
            context.saveGState()
            if activeDrag?.block.segment == block.segment {
                context.setAlpha(0.35)
                context.beginTransparencyLayer(auxiliaryInfo: nil)
            }
            context.addPath(CGPath(roundedRect: rect, cornerWidth: 5, cornerHeight: 5, transform: nil))
            context.clip()
            if title {
                context.setFillColor(NSColor.black.cgColor)
                context.fill(rect)
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                (video.title(of: block) as NSString).draw(in: rect.insetBy(dx: 5, dy: 0).offsetBy(dx: 0, dy: 3),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 9, weight: .semibold),
                                     .foregroundColor: NSColor.white, .paragraphStyle: style])
            }
            let titleHeight = title ? 16.0 : 0
            let imageRect = CGRect(x: rect.minX, y: titleHeight, width: rect.width, height: rect.height - titleHeight)
            context.setFillColor(NSColor(white: 0.07, alpha: 1).cgColor)
            context.fill(imageRect)
            if rect.width >= 3 * pixel {
                drawPictures(video, block: block, rect: imageRect, region: region, in: context)
            }
            let border = rect.insetBy(dx: pixel / 2, dy: pixel / 2)
            context.setStrokeColor(NSColor(white: selected ? 0.60 : 0.36, alpha: 1).cgColor)
            context.setLineWidth(pixel)
            context.addPath(CGPath(roundedRect: border, cornerWidth: 5, cornerHeight: 5, transform: nil))
            context.strokePath()
            if block.isCombined, rect.width >= 13 { drawCombinedMark(in: rect) }
            if activeDrag?.block.segment == block.segment { context.endTransparencyLayer() }
            context.restoreGState()
        }
    }

    private func drawPictures(_ video: TimelineStrip.Video, block: VideoBlock, rect: CGRect,
                              region: CGRect, in context: CGContext) {
        let count = max(1, Int(ceil(rect.width / 61)))
        let width = rect.width / Double(count)
        let first = max(0, min(count, Int(floor((region.minX - rect.minX) / width))))
        let end = max(first, min(count, Int(ceil((region.maxX - rect.minX) / width))))
        for index in first..<end {
            let time = block.start + (Double(index) + 0.5) / Double(count) * block.duration
            guard let picture = video.picture(at: time) else { continue }
            let tile = CGRect(x: rect.minX + Double(index) * width, y: rect.minY, width: width, height: rect.height)
            let fit = max(width / Double(picture.width), tile.height / Double(picture.height))
            let imageWidth = Double(picture.width) * fit
            let imageHeight = Double(picture.height) * fit
            context.saveGState()
            context.clip(to: tile)
            context.translateBy(x: tile.midX, y: tile.midY)
            context.scaleBy(x: 1, y: -1)
            context.draw(picture, in: CGRect(x: -imageWidth / 2, y: -imageHeight / 2, width: imageWidth, height: imageHeight))
            context.restoreGState()
        }
    }

    private func drawCombinedMark(in rect: CGRect) {
        let box = CGRect(x: rect.maxX - 16, y: rect.maxY - 16, width: 14, height: 14)
        NSColor.black.withAlphaComponent(0.65).setFill()
        NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
        combinedMark?.draw(in: box.insetBy(dx: 3, dy: 3), from: .zero,
                           operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func tile(_ block: VideoBlock, in strip: TimelineStrip) -> CGRect {
        CGRect(x: block.start * strip.scale, y: 0, width: max(1, block.duration * strip.scale - 1), height: strip.height)
    }

    private func location(_ event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        return CGPoint(x: local.x + frame.minX, y: local.y)
    }

    private var video: TimelineStrip.Video? {
        guard case .video(let video) = strip?.content else { return nil }
        return video
    }

    private func block(at point: CGPoint) -> VideoBlock? {
        guard let strip, let block = video?.timeline?.block(at: point.x / strip.scale),
              tile(block, in: strip).contains(point) else { return nil }
        return block
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData: UnsafeMutableRawPointer?) -> String {
        guard let video, let block = block(at: CGPoint(x: point.x + frame.minX, y: point.y)) else { return "" }
        return "\(video.title(of: block)) · \(cutClock(block.duration))\nDrag to reorder on Video Track 1"
    }

    override func mouseDown(with event: NSEvent) {
        guard video?.busy == false else { return }
        let point = location(event)
        pressed = block(at: point).map { ($0, point) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressed, let video, !video.busy else { return }
        let point = location(event)
        guard activeDrag != nil || hypot(point.x - pressed.location.x, point.y - pressed.location.y) >= 5 else { return }
        if activeDrag == nil { needsDisplay = true }
        let drag = TrackDrag(block: pressed.block, title: video.title(of: pressed.block), location: point,
                             target: moveTarget(for: pressed.block, at: point))
        activeDrag = drag
        video.drag(drag)
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            pressed = nil
            if activeDrag != nil {
                activeDrag = nil
                video?.drag(nil)
                needsDisplay = true
            }
        }
        guard let pressed, let video, !video.busy else { return }
        if activeDrag != nil {
            if let target = moveTarget(for: pressed.block, at: location(event)) { video.move(pressed.block.segment, target) }
        } else if block(at: location(event))?.segment == pressed.block.segment {
            video.select(pressed.block.segment)
        }
    }

    private func moveTarget(for block: VideoBlock, at point: CGPoint) -> Double? {
        guard let strip, (0...strip.width).contains(point.x), (0...strip.height).contains(point.y) else { return nil }
        return video?.timeline?.movePosition(for: block, near: point.x / strip.scale)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let video, !video.busy, let block = block(at: location(event)) else { return nil }
        menuBlock = block
        let menu = NSMenu()
        menu.autoenablesItems = false
        if block.isCombined {
            let item = menu.addItem(withTitle: "Separate Clips", action: #selector(separateClip), keyEquivalent: "")
            item.target = self
        }
        let item = menu.addItem(withTitle: "Combine Clips", action: #selector(combineClips), keyEquivalent: "")
        item.target = self
        item.isEnabled = video.canCombine
        return menu
    }

    @objc private func combineClips() { video?.combine() }
    @objc private func separateClip() { if let menuBlock { video?.separate(menuBlock.segment) } }

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? {
        guard let strip, let window, let video, let timeline = video.timeline else { return [] }
        let range = TimelineLookup.visible(timeline.blocks, from: visible.minX / strip.scale,
                                           to: visible.maxX / strip.scale, start: \.start, end: \.end)
        var children: [VideoSegment: TimelineClipAccessibility] = [:]
        let ordered = range.map { index in
            let block = timeline.blocks[index]
            let child = accessibilityClips[block.segment] ?? TimelineClipAccessibility()
            children[block.segment] = child
            child.setAccessibilityParent(self)
            child.setAccessibilityRole(.button)
            child.setAccessibilityLabel("\(block.isCombined ? "Combined clip" : video.title(of: block)) from \(cutClock(block.start)) to \(cutClock(block.end))")
            let rect = tile(block, in: strip).offsetBy(dx: -frame.minX, dy: 0).intersection(visibleRect)
            child.setAccessibilityFrame(window.convertToScreen(convert(rect, to: nil)))
            child.setAccessibilitySelected(video.selection == .video(block.segment))
            child.setAccessibilityEnabled(!video.busy)
            child.press = { [weak self] in
                guard let video = self?.video, !video.busy else { return false }
                video.select(block.segment)
                return true
            }
            return child
        }
        accessibilityClips = children
        return ordered
    }
}

@MainActor
private final class TimelineClipAccessibility: NSAccessibilityElement {
    var press: (() -> Bool)?
    override func accessibilityPerformPress() -> Bool { press?() ?? false }
}
