import CoreGraphics

enum RecordingPanelGeometry {
    static func webcamFrame(on screen: CGRect) -> CGRect {
        let bounds = screen.insetBy(dx: 18, dy: 18)
        let diameter = min(156, bounds.width * 0.28, bounds.height * 0.28)
        return CGRect(x: bounds.maxX - diameter, y: bounds.minY, width: diameter, height: diameter)
    }

    static func constrainedOrigin(_ origin: CGPoint, size: CGSize, on screen: CGRect) -> CGPoint {
        CGPoint(x: max(screen.minX, min(origin.x, screen.maxX - size.width)),
                y: max(screen.minY, min(origin.y, screen.maxY - size.height)))
    }

    static func frame(size: CGSize, screen: CGRect, preservingTopLeftOf current: CGRect? = nil) -> CGRect {
        let bounds = screen.insetBy(dx: 12, dy: 12)
        let width = min(size.width, bounds.width)
        let height = min(size.height, bounds.height)
        let x = current?.minX ?? bounds.midX - width / 2
        let top = current?.maxY ?? bounds.maxY - 16
        return CGRect(x: min(max(x, bounds.minX), bounds.maxX - width),
                      y: min(max(top - height, bounds.minY), bounds.maxY - height),
                      width: width, height: height)
    }
}
