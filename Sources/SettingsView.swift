import AppKit
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            RecordingSettings().tabItem { Label("Recording", systemImage: "record.circle") }
            ShortcutSettings().tabItem { Label("Shortcuts", systemImage: "keyboard") }
        }
        .frame(width: 440, height: 460)
        .tint(.gray)
    }
}

private struct RecordingSettings: View {
    @AppStorage(RecordingPreferences.frameRateKey) private var frameRate = 30
    @AppStorage(RecordingPreferences.sizeLimitKey) private var sizeLimit = 3840
    @AppStorage(RecordingPreferences.pointerKey) private var pointer = true
    @AppStorage(RecordingPreferences.hideEditorKey) private var hideEditor = true
    @AppStorage(RecordingPreferences.askAreaKey) private var askArea = true

    var body: some View {
        Form {
            Section {
                Picker("Maximum size", selection: $sizeLimit) {
                    Text("4K").tag(3840)
                    Text("1080p").tag(1920)
                }
                Picker("Frame rate", selection: $frameRate) {
                    ForEach([15, 24, 30, 60], id: \.self) { Text("\($0) fps").tag($0) }
                }
            } footer: {
                Text("A lower size and frame rate use less of your Mac while recording.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Show the pointer", isOn: $pointer)
                Toggle("Hide the Cut window while recording", isOn: $hideEditor)
                Toggle("Ask for an area when recording an app", isOn: $askArea)
            }
        }
        .formStyle(.grouped)
    }
}

private struct ShortcutSettings: View {
    @ObservedObject private var store = ShortcutStore.shared
    @StateObject private var editor = ShortcutEditor()

    var body: some View {
        VStack(spacing: 0) {
            Form {
                ForEach(CutCommand.Group.allCases, id: \.self) { group in
                    Section(group.rawValue) {
                        ForEach(CutCommand.allCases.filter { $0.group == group }) { row($0) }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Text(editor.message ?? "Click a shortcut, then press the new keys.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Reset All") {
                    editor.stop()
                    editor.message = nil
                    store.reset()
                }
                .disabled(!store.isCustomized)
            }
            .padding(12)
        }
        .onDisappear(perform: editor.stop)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if let window = note.object as? NSWindow, window === editor.window { editor.stop() }
        }
    }

    private func row(_ command: CutCommand) -> some View {
        LabeledContent(command.title) {
            Button(editor.editing == command ? "Press keys…" : store[command].label) {
                if editor.editing == command { editor.stop() } else { editor.start(command) }
            }
            .monospacedDigit()
            .accessibilityLabel("\(command.title) shortcut, \(store[command].label)")
        }
    }
}

/// Waits for the next key press and saves it as the shortcut of one command.
@MainActor
private final class ShortcutEditor: ObservableObject {
    @Published private(set) var editing: CutCommand?
    @Published var message: String?
    private var monitor: Any?
    private(set) weak var window: NSWindow?
    private let store = ShortcutStore.shared

    func start(_ command: CutCommand) {
        stop()
        guard let window = NSApp.keyWindow else { return }
        self.window = window
        message = nil
        editing = command
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let captured = MainActor.assumeIsolated {
                guard let self, let window = self.window, window.isKeyWindow, event.window === window else { return false }
                self.receive(event, for: command)
                return true
            }
            return captured ? nil : event
        }
    }

    private func receive(_ event: NSEvent, for command: CutCommand) {
        guard event.keyCode != 53 else { return stop() }
        guard let shortcut = Shortcut(event: event) else {
            message = "Use a letter, number, symbol or Space."
            return
        }
        if let reserved = shortcut.reservedFor {
            message = "\(shortcut.label) is already used for \(reserved)."
        } else if let other = store.conflict(shortcut, for: command) {
            message = "\(shortcut.label) is already used for \(other.title)."
        } else {
            store.set(shortcut, for: command)
            message = nil
            stop()
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        window = nil
        editing = nil
    }
}
