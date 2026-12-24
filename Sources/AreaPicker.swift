import AppKit

/// Outlines the windows of the app to record. Dragging over a window selects a part of it.
@MainActor
final class AreaPicker {
    private var overlays: [CGWindowID: Overlay] = [:]
    private var timer: Timer?
    private let app: NSRunningApplication
    private let changed: (AppArea?) -> Void
    private var area: AppArea?
    private var picking = true

    /// Calls `changed` once, when the person has chosen an area or the whole app.
    init(app: NSRunningApplication, changed: @escaping (AppArea?) -> Void) {
        self.app = app
        self.changed = changed
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        update()
    }

    func close() {
        timer?.invalidate()
        timer = nil
        for overlay in overlays.values { overlay.close() }
        overlays = [:]
    }

    private func finish(_ area: AppArea?) {
        guard picking else { return }
        picking = false
        self.area = area
        update()
        changed(area)
    }

    private func update() {
        let windows = AppWindow.visible(of: app).filter { picking || area == nil || $0.id == area?.window }
        for id in overlays.keys where !windows.contains(where: { $0.id == id }) {
            overlays.removeValue(forKey: id)?.close()
        }
        for window in windows {
            let frame = Self.cocoa(window.frame)
            let overlay = overlays[window.id] ?? Overlay(frame: frame) { [weak self] unit in
                self?.finish(unit.map { AppArea(window: window.id, unit: $0) })
            }
            if overlays[window.id] == nil {
                overlays[window.id] = overlay
                overlay.orderFrontRegardless()
                if picking, overlays.count == 1 { overlay.makeKey() }
            }
            if overlay.frame != frame { overlay.setFrame(frame, display: true) }
            overlay.show(picking: picking, unit: area?.window == window.id ? area?.unit : nil)
        }
    }

    static func cocoa(_ frame: CGRect) -> CGRect {
        CGRect(x: frame.minX, y: CGDisplayBounds(CGMainDisplayID()).height - frame.maxY,
               width: frame.width, height: frame.height)
    }

    /// The dragged part of a view as fractions from its top left, or nil for a click.
    nonisolated static func unit(from start: CGPoint, to end: CGPoint, in size: CGSize) -> CGRect? {
        let drag = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y))
            .intersection(CGRect(origin: .zero, size: size))
        guard !drag.isNull, drag.width >= 40, drag.height >= 40 else { return nil }
        return CGRect(x: drag.minX / size.width, y: drag.minY / size.height,
                      width: drag.width / size.width, height: drag.height / size.height)
    }

    private final class Overlay: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
        private let selection: SelectionView

        init(frame: CGRect, finished: @escaping (CGRect?) -> Void) {
            selection = SelectionView(finished: finished)
            super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            title = "Recording Area"
            isReleasedWhenClosed = false
            isOpaque = false
            backgroundColor = .clear
            hasShadow = false
            level = .floating - 1
            hidesOnDeactivate = false
            isExcludedFromWindowsMenu = true
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            contentView = selection
            makeFirstResponder(selection)
        }

        func show(picking: Bool, unit: CGRect?) {
            ignoresMouseEvents = !picking
            selection.show(picking: picking, unit: unit)
        }
    }

    private final class SelectionView: NSView {
        private let finished: (CGRect?) -> Void
        private var picking = true
        private var unit: CGRect?
        private var start: CGPoint?

        init(finished: @escaping (CGRect?) -> Void) {
            self.finished = finished
            super.init(frame: .zero)
            setAccessibilityElement(true)
            setAccessibilityLabel("Drag to select an area to record")
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { if picking { addCursorRect(bounds, cursor: .crosshair) } }

        func show(picking: Bool, unit: CGRect?) {
            guard start == nil, picking != self.picking || unit != self.unit else { return }
            self.picking = picking
            self.unit = unit
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }

        override func mouseDown(with event: NSEvent) { start = convert(event.locationInWindow, from: nil) }

        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            unit = AreaPicker.unit(from: start, to: convert(event.locationInWindow, from: nil), in: bounds.size)
            needsDisplay = true
        }

        override func mouseUp(with event: NSEvent) {
            guard start != nil else { return }
            start = nil
            finished(unit)
        }

        override func keyDown(with event: NSEvent) {
            if [36, 53, 76].contains(event.keyCode) { finished(nil) } else { super.keyDown(with: event) }
        }

        override func draw(_ dirtyRect: NSRect) {
            let area = unit.map {
                CGRect(x: $0.minX * bounds.width, y: $0.minY * bounds.height,
                       width: $0.width * bounds.width, height: $0.height * bounds.height)
            }
            if picking || area != nil {
                let shade = NSBezierPath(rect: bounds)
                if let area { shade.append(NSBezierPath(rect: area)) }
                shade.windingRule = .evenOdd
                NSColor.black.withAlphaComponent(0.35).setFill()
                shade.fill()
            }
            let outline = NSBezierPath(rect: (area ?? bounds).insetBy(dx: 1, dy: 1))
            outline.lineWidth = 2
            NSColor.white.withAlphaComponent(0.85).setStroke()
            outline.stroke()
            guard picking, area == nil else { return }
            let text = NSAttributedString(string: "Drag to select an area. Click to record the whole app.", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white,
            ])
            let size = text.boundingRect(with: CGSize(width: max(80, bounds.width - 48), height: 200),
                                         options: .usesLineFragmentOrigin).size
            let box = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                             width: size.width, height: size.height)
            NSColor(white: 0.1, alpha: 0.92).setFill()
            NSBezierPath(roundedRect: box.insetBy(dx: -12, dy: -8), xRadius: 8, yRadius: 8).fill()
            text.draw(with: box, options: .usesLineFragmentOrigin)
        }
    }
}

private extension NSWindow.Level {
    static func - (level: NSWindow.Level, offset: Int) -> NSWindow.Level { .init(rawValue: level.rawValue - offset) }
}
