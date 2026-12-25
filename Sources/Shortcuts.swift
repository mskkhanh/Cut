import AppKit
import SwiftUI

struct Shortcut: Codable, Hashable {
    let key: String
    let modifiers: UInt

    init(_ key: String, _ modifiers: NSEvent.ModifierFlags = []) {
        self.key = key
        self.modifiers = modifiers.intersection(Self.supported).rawValue
    }

    /// Ignores keys that do not type a character, such as arrows and Return.
    init?(event: NSEvent) {
        guard let key = event.characters(byApplyingModifiers: [])?.lowercased(), key.count == 1,
              let scalar = key.unicodeScalars.first, scalar.value >= 32, scalar.value != 127,
              !(0xF700...0xF8FF).contains(scalar.value) else { return nil }
        self.init(key, event.modifierFlags)
    }

    private static let supported: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    private var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    var reservedFor: String? {
        guard key.lowercased() == "z" else { return nil }
        if flags == .command { return "Undo" }
        if flags == [.command, .shift] { return "Redo" }
        return nil
    }

    var label: String {
        (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "")
            + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "")
            + (key == " " ? "Space" : key.uppercased())
    }

    var keyboardShortcut: KeyboardShortcut {
        var modifiers: SwiftUI.EventModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        return KeyboardShortcut(KeyEquivalent(Character(key)), modifiers: modifiers)
    }
}

enum CutCommand: String, CaseIterable, Identifiable {
    case newProject, projects, openVideo, export, recorder, pauseRecording, voice, podcast
    case play, split, delete, combineClips, separateClips, trimPauses, zoomFit
    case videoTab, audioTab, captionsTab, filtersTab, presetsTab
    case fullHD, hd, square, portrait, landscape, original, fill, fit
    case recordScreen, recordApp, recordWebcam, recordBoth
    case record, microphone, systemAudio, area, recordings

    enum Group: String, CaseIterable {
        case app = "Cut", editor = "Editor", toolbar = "Recording Toolbar"
    }

    var id: Self { self }

    var group: Group {
        switch self {
        case .newProject, .projects, .openVideo, .export, .recorder, .pauseRecording, .voice, .podcast: .app
        case .recordScreen, .recordApp, .recordWebcam, .recordBoth, .record, .microphone, .systemAudio,
             .area, .recordings: .toolbar
        default: .editor
        }
    }

    private var definition: (title: String, shortcut: Shortcut) {
        switch self {
        case .newProject: ("New Project", Shortcut("n", .command))
        case .projects: ("Projects", Shortcut("p", [.command, .shift]))
        case .openVideo: ("Open Video", Shortcut("o", .command))
        case .export: ("Export as MP4", Shortcut("e", .command))
        case .recorder: ("Recording Toolbar / Stop", Shortcut("5", .command))
        case .pauseRecording: ("Pause or Resume Recording", Shortcut("5", [.command, .option]))
        case .voice: ("Voice", Shortcut("6", .command))
        case .podcast: ("Podcast", Shortcut("7", .command))
        case .play: ("Play or Pause", Shortcut(" "))
        case .split: ("Split", Shortcut("c"))
        case .delete: ("Delete Clip", Shortcut("d"))
        case .combineClips: ("Combine Clips", Shortcut("g", .option))
        case .separateClips: ("Separate Clips", Shortcut("g", [.option, .shift]))
        case .trimPauses: ("Trim Pauses", Shortcut("t", [.command, .shift]))
        case .zoomFit: ("Fit Timeline", Shortcut("0", .command))
        case .videoTab: ("Video", Shortcut("1", .option))
        case .audioTab: ("Audio", Shortcut("2", .option))
        case .captionsTab: ("Captions", Shortcut("3", .option))
        case .filtersTab: ("Filters", Shortcut("4", .option))
        case .presetsTab: ("Presets", Shortcut("5", .option))
        case .fullHD: (OutputSize.fullHD.menuLabel, Shortcut("1", [.control, .option]))
        case .hd: (OutputSize.hd.menuLabel, Shortcut("2", [.control, .option]))
        case .square: (OutputSize.square.menuLabel, Shortcut("3", [.control, .option]))
        case .portrait: (OutputSize.portrait.menuLabel, Shortcut("4", [.control, .option]))
        case .landscape: (OutputSize.landscape.menuLabel, Shortcut("5", [.control, .option]))
        case .original: ("Original Size", Shortcut("6", [.control, .option]))
        case .fill: ("Fill the Frame", Shortcut("f", [.control, .option]))
        case .fit: ("Fit the Whole Picture", Shortcut("g", [.control, .option]))
        case .recordScreen: ("Record the Entire Screen", Shortcut("1"))
        case .recordApp: ("Record One App", Shortcut("2"))
        case .recordWebcam: ("Record the Webcam", Shortcut("3"))
        case .recordBoth: ("Record the Screen and Webcam", Shortcut("4"))
        case .record: ("Start Recording", Shortcut("r"))
        case .microphone: ("Microphone", Shortcut("m"))
        case .systemAudio: ("System Audio", Shortcut("s"))
        case .area: ("Select Area", Shortcut("a"))
        case .recordings: ("Open Cut Recordings in Finder", Shortcut("f"))
        }
    }

    var title: String { definition.title }
    var defaultShortcut: Shortcut { definition.shortcut }

    init(_ size: OutputSize) {
        switch size {
        case .fullHD: self = .fullHD
        case .hd: self = .hd
        case .square: self = .square
        case .portrait: self = .portrait
        case .landscape: self = .landscape
        case .original: self = .original
        }
    }
}

@MainActor
final class ShortcutStore: ObservableObject {
    static let shared = ShortcutStore()

    @Published private var custom: [String: Shortcut]
    private let defaults: UserDefaults
    private static let key = "shortcuts"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        custom = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Shortcut].self, from: $0) } ?? [:]
    }

    subscript(command: CutCommand) -> Shortcut {
        guard let shortcut = custom[command.rawValue], shortcut.reservedFor == nil else { return command.defaultShortcut }
        return shortcut
    }

    var isCustomized: Bool { !custom.isEmpty }

    /// The command that already uses a shortcut where the given command works.
    /// App commands are in the menu bar, so they overlap with both other groups.
    func conflict(_ shortcut: Shortcut, for command: CutCommand) -> CutCommand? {
        CutCommand.allCases.first {
            $0 != command && self[$0] == shortcut
                && ($0.group == command.group || $0.group == .app || command.group == .app)
        }
    }

    func set(_ shortcut: Shortcut, for command: CutCommand) {
        guard shortcut.reservedFor == nil else { return }
        custom[command.rawValue] = shortcut == command.defaultShortcut ? nil : shortcut
        save()
    }

    func reset() {
        custom = [:]
        save()
    }

    private func save() { defaults.set(try? JSONEncoder().encode(custom), forKey: Self.key) }

    func matches(_ command: CutCommand, _ event: NSEvent) -> Bool { Shortcut(event: event) == self[command] }
}

private struct CommandHelp: ViewModifier {
    @ObservedObject private var store = ShortcutStore.shared
    let command: CutCommand
    let help: String?
    let active: Bool

    func body(content: Content) -> some View {
        content
            .keyboardShortcut(active ? store[command].keyboardShortcut : nil)
            .help("\(help ?? command.title) (\(store[command].label))")
    }
}

extension View {
    /// Adds the command's shortcut and a tooltip that shows it.
    func command(_ command: CutCommand, help: String? = nil) -> some View {
        modifier(CommandHelp(command: command, help: help, active: true))
    }

    /// Only the tooltip, for a button whose shortcut is handled by a menu or key monitor.
    func commandHelp(_ command: CutCommand, _ help: String? = nil) -> some View {
        modifier(CommandHelp(command: command, help: help, active: false))
    }
}
