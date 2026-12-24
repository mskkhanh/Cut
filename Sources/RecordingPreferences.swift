import Foundation

enum RecordingPreferences {
    static let frameRateKey = "recordingFrameRate"
    static let sizeLimitKey = "recordingSizeLimit"
    static let pointerKey = "recordingPointer"
    static let hideEditorKey = "recordingHidesEditor"
    static let askAreaKey = "recordingAsksArea"

    static func register() {
        UserDefaults.standard.register(defaults: [
            frameRateKey: 30, sizeLimitKey: 3840, pointerKey: true, hideEditorKey: true, askAreaKey: true,
        ])
    }

    static var frameRate: Int { value(frameRateKey, 30) }
    /// The longest side of a screen or app recording, in pixels.
    static var sizeLimit: Int { value(sizeLimitKey, 3840) }
    static var showsPointer: Bool { value(pointerKey, true) }
    static var hidesEditor: Bool { value(hideEditorKey, true) }
    static var asksForArea: Bool { value(askAreaKey, true) }

    private static func value<T>(_ key: String, _ fallback: T) -> T {
        UserDefaults.standard.object(forKey: key) as? T ?? fallback
    }
}
