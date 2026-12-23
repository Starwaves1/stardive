import Foundation
import Testing
@testable import StardiveCore

struct SettingsTests {
    let dir = FileManager.default.temporaryDirectory.appending(path: "stardive-settings-\(UUID().uuidString)")
    var file: SettingsFile { SettingsFile(url: dir.appending(path: "settings.json")) }
    var noLegacy: URL { dir.appending(path: "none.toml") }

    @Test func defaultsComeFromCode() {
        let (s, warning) = file.load(legacy: noLegacy)
        #expect(s == StardiveSettings())
        #expect(warning == nil)
        #expect(s.model == .sonnet && s.talkKey == .rightOption && s.callHotkey == .rightCommand && s.scripts && s.memory)
    }

    @Test func savesPrivatelyAndLoadsBack() throws {
        var s = StardiveSettings()
        s.model = .opus
        s.talkKey = .f15
        s.bubbleTime = 1.5
        s.showPanelOnTask = true
        try file.save(s)
        #expect(file.load(legacy: noLegacy).settings == s)
        let mode = try FileManager.default.attributesOfItem(atPath: file.url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as? [String: Any]
        #expect(raw?["version"] as? Int == 1)
        #expect(raw?["talk_key"] as? String == "f15")
    }

    @Test func unknownKeysSurviveASave() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"version": 2, "future_thing": {"a": 1}, "model": "haiku"}"#.utf8).write(to: file.url)
        var s = file.load(legacy: noLegacy).settings
        #expect(s.model == .haiku)
        s.maxWords = 8
        try file.save(s)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as? [String: Any]
        #expect((raw?["future_thing"] as? [String: Any])?["a"] as? Int == 1)
        #expect(raw?["max_words"] as? Int == 8)
    }

    @Test func aBadFileFallsBackToDefaultsWithAWarning() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: file.url)
        let (s, warning) = file.load(legacy: noLegacy)
        #expect(s == StardiveSettings())
        #expect(warning == "settings.json couldn't be read; using defaults")
        try Data(#"{"model": "gpt", "max_words": 500, "talk_key": 7}"#.utf8).write(to: file.url)
        let odd = file.load(legacy: noLegacy).settings
        #expect(odd.model == .sonnet)
        #expect(odd.maxWords == 40)
    }

    @Test func theOldConfigFileCarriesOver() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacy = dir.appending(path: "config.toml")
        try Data("voice_engine = apple\ncall_hotkey = right_control\ncall_silence = 1.4\n".utf8).write(to: legacy)
        let s = file.load(legacy: legacy).settings
        #expect(s.voiceEngine == .apple && s.callHotkey == .rightControl && s.callSilence == 1.4)
    }

    @Test func theTalkKeyAndCallToggleNeverShareAKey() {
        var s = StardiveSettings()
        s.talkKey = .rightCommand
        #expect(s.normalized().callHotkey == .off)
        s.talkKey = .f13
        #expect(s.normalized().callHotkey == .rightCommand)
    }

    @Test func modelScriptsAndMemoryReachTheClaudeCommand() {
        var s = StardiveSettings()
        s.model = .haiku
        s.scripts = false
        s.memory = false
        let options = s.sessionOptions(SessionOptions())
        let args = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: [], model: options.model, scripts: options.scripts)
        #expect(args[args.firstIndex(of: "--model")! + 1] == "haiku")
        #expect(args[args.firstIndex(of: "--tools")! + 1] == "WebSearch")
        #expect(options.memory == nil)
        #expect(StardiveSettings().sessionOptions(SessionOptions()).memory != nil)
    }

    @Test func opusFastSavesAndRunsAsOpusWithFastMode() throws {
        var s = StardiveSettings()
        s.model = .opusFast
        try file.save(s)
        #expect(file.load(legacy: noLegacy).settings.model == .opusFast)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as? [String: Any]
        #expect(raw?["model"] as? String == "opus-fast")
        let options = s.sessionOptions(SessionOptions())
        #expect(options.model == "opus" && options.fastMode)
        #expect(StardiveSettings.Model.allCases.filter(\.isFastMode) == [.opusFast])
        #expect(StardiveSettings.Model.allCases.map(\.cliModel) == ["sonnet", "opus", "haiku", "opus"])
        #expect(!StardiveSettings().sessionOptions(SessionOptions()).fastMode)
    }

    @Test func memoryOffHidesTheMemoryTools() async {
        let off = StardiveTools(desktop: RecordingDesktop(), overlay: RecordingOverlay(), memory: nil, log: { _ in })
        #expect(!off.offered.contains { $0["name"]?.string?.hasPrefix("memory_") == true })
        #expect(await off.call("memory_list", [:]).isError)
        let on = StardiveTools(desktop: RecordingDesktop(), overlay: RecordingOverlay(), log: { _ in })
        #expect(on.offered.count == StardiveTools.definitions.count)
    }

    @Test func theHoldKeyDrivesTheKeyMonitor() {
        #expect(TalkKey.rightOption.edge(.flagsChanged, keyCode: 61, flags: 0x80140) == .down)
        #expect(TalkKey.rightOption.edge(.flagsChanged, keyCode: 61, flags: 0x100) == .up)
        #expect(TalkKey.rightOption.edge(.flagsChanged, keyCode: 58, flags: 0x80120) == nil)
        #expect(TalkKey.rightCommand.edge(.flagsChanged, keyCode: 54, flags: 0x100110) == .down)
        #expect(TalkKey.rightControl.edge(.flagsChanged, keyCode: 62, flags: 0x42100) == .down)
        #expect(TalkKey.f13.edge(.keyDown, keyCode: 105, flags: 0) == .down)
        #expect(TalkKey.f13.edge(.keyUp, keyCode: 105, flags: 0) == .up)
        #expect(TalkKey.f13.edge(.keyDown, keyCode: 107, flags: 0) == nil)
        #expect(TalkKey.f20.edge(.flagsChanged, keyCode: 90, flags: 0) == nil)
    }

    @Test func hintsNameTheConfiguredKeys() {
        #expect(TalkKey.rightOption.phrase == "right ⌥")
        #expect(TalkKey.rightCommand.phrase == "right ⌘")
        #expect(TalkKey.f15.phrase == "F15")
        #expect(CallHotkey.rightShift.phrase == "double-tap right ⇧")
        #expect(CallHotkey.off.phrase == nil)
    }

    @Test func bubbleSettingsChangeSizeTimingAndLength() {
        var r = Replies()
        let t0 = Date(timeIntervalSince1970: 0)
        r.settings = ReplySettings(size: 22, timeScale: 2, maxWords: 6)
        r.say(Bubble("Opened Safari for you now."), pointer: .zero, at: t0)
        #expect(r.current?.bubble.style.size == 22)
        #expect(r.current?.until == t0 + 2 * Replies.lifetime)
        r.say(Bubble("Big", style: Bubble.Style(size: 40)), pointer: .zero, at: t0)
        #expect(r.current?.bubble.style.size == 40)
    }
}
