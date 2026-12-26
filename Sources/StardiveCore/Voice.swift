import Foundation

/// Who turns the user's speech into text for one push-to-talk hold.
public enum Listener: String, Sendable {
    case wispr = "Wispr"
    case apple = "Apple"
}

/// `voice_engine`: auto and wispr both mean Wispr Flow for push-to-talk whenever it runs (Apple otherwise); apple forces
/// Apple on-device.
public enum VoiceEngine: String, Sendable {
    case auto, wispr, apple
}

/// `~/.config/stardive/config.toml`: `key = value` lines, `#` comments.
public struct StardiveConfig: Sendable, Equatable {
    public var voiceEngine: VoiceEngine = .auto
    public var callHotkey: CallHotkey = .rightCommand
    /// Seconds of quiet that end an utterance on a call.
    public var callSilence: TimeInterval = 0.9

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/stardive/config.toml")
    }

    public init(voiceEngine: VoiceEngine = .auto) {
        self.voiceEngine = voiceEngine
    }

    public init(parsing text: String) {
        for line in text.split(whereSeparator: \.isNewline) {
            let content = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let parts = content.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "voice_engine": VoiceEngine(rawValue: parts[1].lowercased()).map { voiceEngine = $0 }
            case "call_hotkey": CallHotkey(rawValue: parts[1].lowercased()).map { callHotkey = $0 }
            case "call_silence": Double(parts[1]).map { callSilence = min(max($0, 0.4), 5) }
            default: break
            }
        }
    }

    public static func load(_ url: URL = defaultURL) -> StardiveConfig {
        (try? String(contentsOf: url, encoding: .utf8)).map(StardiveConfig.init(parsing:)) ?? StardiveConfig()
    }
}

/// A process CoreAudio reports as doing audio I/O.
public struct AudioUser: Sendable, Equatable {
    public var pid: Int32
    public var bundleID: String
    public var name: String
    public var input: Bool

    public init(pid: Int32, bundleID: String, name: String, input: Bool) {
        (self.pid, self.bundleID, self.name, self.input) = (pid, bundleID, name, input)
    }

    /// Who this is for `OtherCallWatch`: the bundle id, or the pid for a process without one (else every unbundled
    /// process would share "" and one on the mic at call start would excuse all the others).
    public var callKey: String { bundleID.isEmpty ? "pid:\(pid)" : bundleID }
}

public enum CallDetector {
    public static let wisprPrefix = "com.electron.wispr-flow"

    /// System services that listen or capture without a call: Siri, dictation, Voice Control, screen capture.
    static let background: Set<String> = [
        "com.apple.CoreSpeech", "com.apple.corespeechd_system", "com.apple.assistantd", "com.apple.Siri",
        "com.apple.accessibility.heard", "com.apple.universalaccessd", "com.apple.replayd",
    ]

    /// Dictation apps (Wispr Flow, macOS dictation) with the mic open: the user is talking to them, not to Stardive.
    static let dictationApps = [wisprPrefix, "com.apple.inputmethod.ironwood", "com.apple.DictationIM", "com.apple.SpeechRecognitionCore"]

    public static func dictating(among users: [AudioUser]) -> Bool {
        users.contains { user in user.input && dictationApps.contains { user.bundleID.hasPrefix($0) } }
    }

    /// The process that makes this a call, if any: another app holding the microphone. Audio out alone doesn't count
    /// (Discord plays notifications and streams with no call).
    public static func call(among users: [AudioUser], stardivePID: Int32) -> AudioUser? {
        callers(among: users, stardivePID: stardivePID).first
    }

    /// Every other app holding the microphone.
    public static func callers(among users: [AudioUser], stardivePID: Int32) -> [AudioUser] {
        users.filter { user in
            user.input && user.pid != stardivePID && !user.bundleID.hasPrefix(wisprPrefix) && !background.contains(user.bundleID)
        }
    }
}

/// Push-to-talk's engine. Another app's call doesn't matter here (Wispr only listens while the user holds the key); it only
/// pauses Stardive's own call mode, which always listens with Apple on-device.
public enum VoiceChoice {
    public static func choose(_ engine: VoiceEngine, wisprRunning: Bool) -> (listener: Listener, reason: String) {
        switch engine {
        case .apple: (.apple, "voice_engine = apple")
        case _ where !wisprRunning: (.apple, "Wispr Flow isn't running")
        case .auto, .wispr: (.wispr, "Wispr Flow is running")
        }
    }
}

