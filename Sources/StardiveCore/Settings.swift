import Foundation

/// Everything the user can change in Settings. Defaults live here; the file only overrides them.
public struct StardiveSettings: Sendable, Equatable {
    public enum Model: String, Sendable, CaseIterable {
        case sonnet, opus, haiku
        /// Opus with fast output. It bills to Extra Usage, so it needs that turned on in the user's Claude account.
        case opusFast = "opus-fast"

        /// What `claude --model` takes. The CLI has no fast-mode model; fast mode is the `fastMode` setting.
        public var cliModel: String {
            switch self {
            case .sonnet: "sonnet"
            case .opus, .opusFast: "opus"
            case .haiku: "haiku"
            }
        }

        public var isFastMode: Bool { self == .opusFast }
    }

    public static let version = 1

    public var model = Model.sonnet
    public var voiceEngine = VoiceEngine.auto
    public var talkKey = TalkKey.rightOption
    public var callSilence: Double = 0.9
    public var callHotkey = CallHotkey.rightCommand
    public var autoPauseInCalls = true
    /// On calls, act only on what the user starts with "Stardive" (new tasks and follow-ups).
    public var callWakeWord = false
    public var bubbleSize: Double = 15
    /// Multiplies how long timed bubbles stay.
    public var bubbleTime: Double = 1
    public var maxWords = 12
    public var scripts = true
    public var memory = true
    public var launchAtLogin = false
    public var showPanelOnTask = false
    /// Tint Stardive with each display's wallpaper; off uses the system accent color.
    public var matchWallpaper = true
    /// Connector ids (claude_ai_Notion) every session may use.
    public var connectorsAlways: [String] = []

    public init() {}

    /// The talk key and the call toggle can't share a key; the call toggle gives way.
    public func normalized() -> StardiveSettings {
        var s = self
        s.callSilence = min(max(s.callSilence, 0.4), 5)
        s.bubbleSize = min(max(s.bubbleSize, 10), 40)
        s.bubbleTime = min(max(s.bubbleTime, 0.5), 4)
        s.maxWords = min(max(s.maxWords, 4), 40)
        if let call = s.callHotkey.key, let talk = s.talkKey.modifier, call.code == talk.code { s.callHotkey = .off }
        return s
    }

    public var replyStyle: ReplySettings {
        ReplySettings(size: bubbleSize, timeScale: bubbleTime, maxWords: maxWords)
    }
}

/// The key held for push-to-talk: a right-hand modifier, or F13–F20.
public enum TalkKey: String, Sendable, CaseIterable {
    case rightOption = "right_option", rightCommand = "right_command", rightControl = "right_control"
    case f13, f14, f15, f16, f17, f18, f19, f20

    public enum Edge: Sendable, Equatable { case down, up }

    /// Virtual key code and device-specific flag bit, for modifier keys.
    public var modifier: (code: UInt16, mask: UInt)? {
        switch self {
        case .rightOption: (61, 0x40)
        case .rightCommand: (54, 0x10)
        case .rightControl: (62, 0x2000)
        default: nil
        }
    }

    public var functionKeyCode: UInt16? {
        switch self {
        case .f13: 105
        case .f14: 107
        case .f15: 113
        case .f16: 106
        case .f17: 64
        case .f18: 79
        case .f19: 80
        case .f20: 90
        default: nil
        }
    }

    public var label: String {
        switch self {
        case .rightOption: "Right ⌥"
        case .rightCommand: "Right ⌘"
        case .rightControl: "Right ⌃"
        default: rawValue.uppercased()
        }
    }

    /// The key's name mid-sentence: "right ⌥", "F13".
    public var phrase: String {
        modifier == nil ? label : "right " + label.dropFirst("Right ".count)
    }

    public enum EventKind: Sendable { case flagsChanged, keyDown, keyUp }

    /// What a key event means for this talk key. Auto-repeat key-downs are the caller's to drop.
    public func edge(_ kind: EventKind, keyCode: UInt16, flags: UInt) -> Edge? {
        if let (code, mask) = modifier {
            guard kind == .flagsChanged, keyCode == code else { return nil }
            return flags & mask != 0 ? .down : .up
        }
        guard keyCode == functionKeyCode else { return nil }
        switch kind {
        case .keyDown: return .down
        case .keyUp: return .up
        case .flagsChanged: return nil
        }
    }
}

extension CallHotkey: CaseIterable {
    public static let allCases: [CallHotkey] = [.rightCommand, .rightControl, .rightShift, .off]

    public var label: String {
        switch self {
        case .rightCommand: "Double-tap right ⌘"
        case .rightControl: "Double-tap right ⌃"
        case .rightShift: "Double-tap right ⇧"
        case .off: "Off"
        }
    }

    /// The gesture mid-sentence ("double-tap right ⌘"), or nil when calls have no hotkey.
    public var phrase: String? {
        self == .off ? nil : "d" + label.dropFirst()
    }
}

/// ~/.local/share/stardive/settings.json: one versioned JSON object, mode 0600. Keys this version doesn't know are kept.
public struct SettingsFile: Sendable {
    public let url: URL

    public static var defaultURL: URL { StardiveLog.directory.appending(path: "settings.json") }

    public init(url: URL = SettingsFile.defaultURL) {
        self.url = url
    }

    /// The settings, and a warning when the file was unreadable and defaults were used. With no file yet, the old
    /// config.toml's voice settings carry over.
    public func load(legacy: URL = StardiveConfig.defaultURL) -> (settings: StardiveSettings, warning: String?) {
        guard let data = try? Data(contentsOf: url) else { return (Self.migrate(StardiveConfig.load(legacy)), nil) }
        guard case .object(let raw)? = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return (StardiveSettings(), "settings.json couldn't be read; using defaults")
        }
        return (Self.decode(raw), nil)
    }

    public func save(_ settings: StardiveSettings) throws {
        var raw: [String: JSONValue] = [:]
        if let data = try? Data(contentsOf: url), case .object(let old)? = try? JSONDecoder().decode(JSONValue.self, from: data) { raw = old }
        for (key, value) in Self.encode(settings.normalized()) {
            if case .object(var old)? = raw[key], case .object(let new) = value {
                for (k, v) in new { old[k] = v }
                raw[key] = .object(old)
            } else {
                raw[key] = value
            }
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(JSONValue.object(raw)).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func migrate(_ config: StardiveConfig) -> StardiveSettings {
        var s = StardiveSettings()
        s.voiceEngine = config.voiceEngine
        s.callHotkey = config.callHotkey
        s.callSilence = config.callSilence
        return s.normalized()
    }

    static func decode(_ raw: [String: JSONValue]) -> StardiveSettings {
        var s = StardiveSettings()
        func string(_ key: String) -> String? { raw[key]?.string }
        func number(_ key: String) -> Double? { raw[key]?.double }
        func flag(_ key: String) -> Bool? { if case .bool(let b)? = raw[key] { b } else { nil } }
        string("model").flatMap { StardiveSettings.Model(rawValue: $0) }.map { s.model = $0 }
        string("voice_engine").flatMap { VoiceEngine(rawValue: $0) }.map { s.voiceEngine = $0 }
        string("talk_key").flatMap { TalkKey(rawValue: $0) }.map { s.talkKey = $0 }
        number("call_silence").map { s.callSilence = $0 }
        string("call_hotkey").flatMap { CallHotkey(rawValue: $0) }.map { s.callHotkey = $0 }
        flag("auto_pause_in_calls").map { s.autoPauseInCalls = $0 }
        flag("call_wake_word").map { s.callWakeWord = $0 }
        number("bubble_size").map { s.bubbleSize = $0 }
        number("bubble_time").map { s.bubbleTime = $0 }
        number("max_words").map { s.maxWords = Int($0) }
        flag("scripts").map { s.scripts = $0 }
        flag("memory").map { s.memory = $0 }
        flag("launch_at_login").map { s.launchAtLogin = $0 }
        flag("show_panel_on_task").map { s.showPanelOnTask = $0 }
        flag("match_wallpaper").map { s.matchWallpaper = $0 }
        raw["connectors"]?["always"]?.array.map { s.connectorsAlways = $0.compactMap(\.string) }
        return s.normalized()
    }

    static func encode(_ s: StardiveSettings) -> [String: JSONValue] {
        [
            "version": .number(Double(StardiveSettings.version)),
            "model": .string(s.model.rawValue),
            "voice_engine": .string(s.voiceEngine.rawValue),
            "talk_key": .string(s.talkKey.rawValue),
            "call_silence": .number(s.callSilence),
            "call_hotkey": .string(s.callHotkey.rawValue),
            "auto_pause_in_calls": .bool(s.autoPauseInCalls),
            "call_wake_word": .bool(s.callWakeWord),
            "bubble_size": .number(s.bubbleSize),
            "bubble_time": .number(s.bubbleTime),
            "max_words": .number(Double(s.maxWords)),
            "scripts": .bool(s.scripts),
            "memory": .bool(s.memory),
            "launch_at_login": .bool(s.launchAtLogin),
            "show_panel_on_task": .bool(s.showPanelOnTask),
            "match_wallpaper": .bool(s.matchWallpaper),
            "connectors": .object(["always": .array(s.connectorsAlways.map(JSONValue.string))]),
        ]
    }
}
