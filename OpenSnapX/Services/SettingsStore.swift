import Foundation

@MainActor
final class SettingsStore {
    static let shared = SettingsStore()
    static let disabledHistoryRetentionDays = -1

    private enum Key {
        static let completedOnboarding = "completedOnboarding"
        static let historyRetentionDays = "historyRetentionDays"
        static let includeCursor = "includeCursor"
        static let freezeScreenWhileSelecting = "freezeScreenWhileSelecting"
        static let captureSoundEnabled = "captureSoundEnabled"
        static let launchAtLogin = "launchAtLogin"
        static let exportFormat = "exportFormat"
        static let jpegQuality = "jpegQuality"
        static let mcpEnabled = "mcpEnabled"
        static let smartRedactAppleIntelligenceEnabled = "smartRedactAppleIntelligenceEnabled"
        static let postCaptureActionPrefix = "postCaptureAction."
        static let editorToolStyles = "editorToolStyles"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var registeredDefaults: [String: Any] = [
            Key.historyRetentionDays: 7,
            Key.includeCursor: false,
            Key.captureSoundEnabled: true,
            Key.freezeScreenWhileSelecting: true,
            Key.launchAtLogin: false,
            Key.exportFormat: ExportFormat.png.rawValue,
            Key.jpegQuality: ExportOptions.defaultJPEGQuality,
            Key.mcpEnabled: false,
            Key.smartRedactAppleIntelligenceEnabled: true
        ]
        for mode in CaptureMode.allCases {
            registeredDefaults[postCaptureActionKey(for: mode)] = PostCaptureAction.defaultAction(for: mode).rawValue
        }
        defaults.register(defaults: registeredDefaults)
    }

    var completedOnboarding: Bool {
        get { defaults.bool(forKey: Key.completedOnboarding) }
        set { defaults.set(newValue, forKey: Key.completedOnboarding) }
    }

    var historyRetentionDays: Int {
        get { defaults.integer(forKey: Key.historyRetentionDays) }
        set { defaults.set(newValue, forKey: Key.historyRetentionDays) }
    }

    var isHistoryEnabled: Bool {
        historyRetentionDays != Self.disabledHistoryRetentionDays
    }

    var includeCursor: Bool {
        get { defaults.bool(forKey: Key.includeCursor) }
        set { defaults.set(newValue, forKey: Key.includeCursor) }
    }

    var captureSoundEnabled: Bool {
        get { defaults.bool(forKey: Key.captureSoundEnabled) }
        set { defaults.set(newValue, forKey: Key.captureSoundEnabled) }
    }

    /// Capture the screen before showing the area-selection overlay and select
    /// against that frozen image (also enables the magnifier loupe).
    var freezeScreenWhileSelecting: Bool {
        get { defaults.bool(forKey: Key.freezeScreenWhileSelecting) }
        set { defaults.set(newValue, forKey: Key.freezeScreenWhileSelecting) }
    }

    var launchAtLogin: Bool {
        get { defaults.bool(forKey: Key.launchAtLogin) }
        set { defaults.set(newValue, forKey: Key.launchAtLogin) }
    }

    var exportFormat: ExportFormat {
        get { ExportFormat(rawValue: defaults.string(forKey: Key.exportFormat) ?? "") ?? .png }
        set { defaults.set(newValue.rawValue, forKey: Key.exportFormat) }
    }

    var jpegQuality: Double {
        get { min(max(defaults.double(forKey: Key.jpegQuality), 0.1), 1) }
        set { defaults.set(min(max(newValue, 0.1), 1), forKey: Key.jpegQuality) }
    }

    var exportOptions: ExportOptions {
        ExportOptions(format: exportFormat, jpegQuality: jpegQuality)
    }

    var mcpEnabled: Bool {
        get { defaults.bool(forKey: Key.mcpEnabled) }
        set { defaults.set(newValue, forKey: Key.mcpEnabled) }
    }

    /// When true, Smart Redact may use Apple's on-device Foundation Model on supported Macs.
    var smartRedactAppleIntelligenceEnabled: Bool {
        get { defaults.bool(forKey: Key.smartRedactAppleIntelligenceEnabled) }
        set { defaults.set(newValue, forKey: Key.smartRedactAppleIntelligenceEnabled) }
    }

    /// Last-used annotation styles per editor tool, text style and recent fonts.
    /// Unreadable or missing data falls back to the defaults.
    var editorToolStyles: EditorToolStyles {
        get {
            guard let data = defaults.data(forKey: Key.editorToolStyles),
                  let styles = try? JSONDecoder().decode(EditorToolStyles.self, from: data) else {
                return EditorToolStyles()
            }
            return styles
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: Key.editorToolStyles)
        }
    }

    func postCaptureAction(for mode: CaptureMode) -> PostCaptureAction {
        let fallback = PostCaptureAction.defaultAction(for: mode)
        guard let rawValue = defaults.string(forKey: postCaptureActionKey(for: mode)),
              let action = PostCaptureAction(rawValue: rawValue),
              action.isAvailable(for: mode) else {
            return fallback
        }
        return action
    }

    func setPostCaptureAction(_ action: PostCaptureAction, for mode: CaptureMode) {
        let validAction = action.isAvailable(for: mode) ? action : PostCaptureAction.defaultAction(for: mode)
        defaults.set(validAction.rawValue, forKey: postCaptureActionKey(for: mode))
    }

    func shortcut(for action: ShortcutAction) -> ShortcutDefinition {
        guard let data = defaults.data(forKey: shortcutKey(for: action)),
              var shortcut = try? JSONDecoder().decode(ShortcutDefinition.self, from: data) else {
            return action.defaultShortcut
        }
        if let keyLabel = ShortcutDefinition.numberRowKeyLabel(for: shortcut.keyCode),
           shortcut.keyLabel != keyLabel {
            shortcut.keyLabel = keyLabel
            setShortcut(shortcut, for: action)
        }
        return shortcut
    }

    func setShortcut(_ shortcut: ShortcutDefinition, for action: ShortcutAction) {
        guard let data = try? JSONEncoder().encode(shortcut) else { return }
        defaults.set(data, forKey: shortcutKey(for: action))
    }

    var shortcutDefinitions: [ShortcutAction: ShortcutDefinition] {
        Dictionary(uniqueKeysWithValues: ShortcutAction.allCases.map { ($0, shortcut(for: $0)) })
    }

    private func shortcutKey(for action: ShortcutAction) -> String {
        "shortcut.\(action.rawValue)"
    }

    private func postCaptureActionKey(for mode: CaptureMode) -> String {
        "\(Key.postCaptureActionPrefix)\(mode.rawValue)"
    }
}
