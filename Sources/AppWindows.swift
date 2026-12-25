import AppKit

/// A part of one window, stored in fractions so it follows moves and resizes.
struct AppArea: Equatable {
    let window: CGWindowID
    let unit: CGRect

    func rect(in size: CGSize) -> CGRect {
        CGRect(x: unit.minX * size.width, y: unit.minY * size.height,
               width: unit.width * size.width, height: unit.height * size.height).integral
            .intersection(CGRect(origin: .zero, size: size))
    }
}

/// Reads window positions from the window server. This takes a fraction of a millisecond,
/// so it can run often while recording. Frames start at the top left of the main display.
struct AppWindow: Equatable {
    let id: CGWindowID
    let process: pid_t
    let frame: CGRect

    static func visible(of app: NSRunningApplication) -> [AppWindow] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[CFString: Any]] ?? []
        var members: [pid_t: Bool] = [:]
        return list.compactMap { info in
            // Layers from the Dock up hold menus and status items, not app windows.
            guard let layer = info[kCGWindowLayer] as? Int, (0..<20).contains(layer),
                  (info[kCGWindowAlpha] as? Double ?? 1) > 0,
                  let id = info[kCGWindowNumber] as? CGWindowID, let process = info[kCGWindowOwnerPID] as? pid_t,
                  let bounds = info[kCGWindowBounds] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.width >= 100, frame.height >= 100 else { return nil }
            let member = members[process] ?? belongs(process, name: info[kCGWindowOwnerName] as? String, to: app)
            members[process] = member
            return member ? AppWindow(id: id, process: process, frame: frame) : nil
        }
    }

    private static func belongs(_ process: pid_t, name: String?, to app: NSRunningApplication) -> Bool {
        if process == app.processIdentifier { return true }
        let other = NSRunningApplication(processIdentifier: process)
        return isHelper(identifier: other?.bundleIdentifier, name: other?.localizedName ?? name, path: other?.bundleURL?.path,
                        ofIdentifier: app.bundleIdentifier, name: app.localizedName, path: app.bundleURL?.path)
    }

    /// Chat apps can show a call in a separate helper app, such as "Zalo Call" for Zalo.
    static func isHelper(identifier: String?, name: String?, path: String?,
                         ofIdentifier parent: String?, name parentName: String?, path parentPath: String?) -> Bool {
        if let path, let parentPath, path.hasPrefix(parentPath + "/") { return true }
        guard let identifier, let parent, !parent.isEmpty else { return false }
        if identifier.hasPrefix(parent + ".") { return true }
        guard let name, let parentName, !parentName.isEmpty, name.hasPrefix(parentName) else { return false }
        let vendor = parent.split(separator: ".").prefix(2)
        return vendor.count == 2 && vendor == identifier.split(separator: ".").prefix(2)
    }
}

/// What the picture shows. One window is captured by itself, so macOS follows it when it
/// moves, is covered, or changes Space. Several windows are captured from their display.
struct AppScene: Equatable {
    enum Source: Equatable {
        case window(CGWindowID)
        case display(CGDirectDisplayID, Set<pid_t>)
    }

    let source: Source
    /// In the window's or the display's own coordinates.
    let area: CGRect

    init?(windows: [AppWindow], area: AppArea?, displays: [(id: CGDirectDisplayID, frame: CGRect)]) {
        if let area {
            guard let window = windows.first(where: { $0.id == area.window }) else { return nil }
            source = .window(window.id)
            self.area = area.rect(in: window.frame.size)
        } else if windows.count == 1 {
            source = .window(windows[0].id)
            self.area = CGRect(origin: .zero, size: windows[0].frame.size)
        } else {
            func shared(_ a: CGRect, _ b: CGRect) -> CGFloat {
                let part = a.intersection(b)
                return part.isNull ? 0 : part.width * part.height
            }
            guard let largest = windows.map(\.frame).max(by: { $0.width * $0.height < $1.width * $1.height }),
                  let display = displays.max(by: { shared($0.frame, largest) < shared($1.frame, largest) }) else { return nil }
            let parts = windows.map { $0.frame.intersection(display.frame) }.filter { !$0.isNull && !$0.isEmpty }
            guard let first = parts.first else { return nil }
            source = .display(display.id, Set(windows.map(\.process)))
            self.area = parts.dropFirst().reduce(first) { $0.union($1) }
                .offsetBy(dx: -display.frame.minX, dy: -display.frame.minY).integral
        }
    }

    static func current(of app: NSRunningApplication, area: AppArea?) -> AppScene? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        return AppScene(windows: AppWindow.visible(of: app), area: area,
                        displays: ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) })
    }
}
