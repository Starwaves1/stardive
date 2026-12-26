import CoreGraphics
import Foundation
import Testing
@testable import StardiveCore

/// Gated tools wait out the user's voice hold and refuse while a request waits for the user, including between chunks of a long `type`.
@Suite(.deadlockLimit)
struct InputGateTests {
    let desktop = RecordingDesktop()
    let overlay = RecordingOverlay()
    let sink = LogSink()

    func tools(pauseLimit: Duration = .seconds(10)) -> StardiveTools {
        StardiveTools(desktop: desktop, overlay: overlay, settle: .zero, gatePoll: .milliseconds(5),
                      pauseLimit: pauseLimit, seen: .testing, log: sink.write)
    }

    func text(_ out: ToolOutput) -> String { out.content.first?["text"]?.string ?? "" }

    func typedChunks() async -> [String] {
        await desktop.actions.compactMap { if case .type(let s) = $0 { s } else { nil } }
    }

    func spotify() async {
        let dell = DisplayInfo(id: 2, name: "DELL U2720Q", frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080), isMain: false)
        let builtIn = await desktop.displays()[0]
        await desktop.set(displays: [builtIn, dell], front: 1)
        await desktop.set(windows: [WindowInfo(app: "Spotify", pid: 9, title: "Spotify", bounds: CGRect(x: 100, y: 100, width: 1000, height: 700), display: 1)])
    }

    static let windowCalls: [(String, [String: JSONValue])] = [
        ("move_window", ["app": "Spotify", "display": "dell"]),
        ("set_fullscreen", ["app": "Spotify", "on": .bool(true)]),
    ]

    @Test(arguments: [0, 1]) func windowChangesWaitOutAVoiceHold(_ which: Int) async {
        await spotify()
        await overlay.pause(true)
        let (name, args) = Self.windowCalls[which]
        let tools = tools()
        let call = Task { await tools.call(name, args) }
        try? await Task.sleep(for: .milliseconds(60))
        #expect(await desktop.changes.isEmpty)
        await overlay.pause(false)
        #expect(await !call.value.isError)
        #expect(await desktop.changes.count == 1)
        #expect(sink.lines.contains("waited while the user talked"))
    }

    /// The user starts talking while the screen watcher warms up, after the first check.
    @Test func aVoiceHoldThatBeginsWhileAnActionWarmsUpStillHoldsItBack() async {
        let overlay = overlay
        await desktop.onStart { await overlay.pause(true) }
        let tools = tools()
        let call = Task { await tools.call("click", ["x": 10, "y": 10]) }
        try? await Task.sleep(for: .milliseconds(60))
        #expect(await desktop.actions.isEmpty)
        await overlay.pause(false)
        #expect(await !call.value.isError)
        #expect(await desktop.actions.count == 1)
    }

    @Test(arguments: [0, 1]) func windowChangesRefuseWhileARequestWaits(_ which: Int) async {
        await spotify()
        await overlay.ask()
        let (name, args) = Self.windowCalls[which]
        let out = await tools().call(name, args)
        #expect(out.isError)
        #expect(text(out) == "Error: waiting for the user's answer")
        #expect(await desktop.changes.isEmpty)
    }

    @Test func shortTextTypesInOneChunkAndSettlesOnce() async {
        let out = await tools().call("type", ["text": "hello world!"])
        #expect(!out.isError)
        #expect(text(out).hasPrefix("typed 12 characters, "))
        #expect(await typedChunks() == ["hello world!"])
        #expect(await desktop.settleCount == 1)
    }

    @Test func longTextTypesInChunksButSettlesOnce() async {
        let line = String(repeating: "abcdefghij", count: 3)
        let out = await tools().call("type", ["text": .string(line)])
        #expect(!out.isError)
        let expected: [String] = [String(line.prefix(12)), String(line.dropFirst(12).prefix(12)), String(line.suffix(6))]
        #expect(await typedChunks() == expected)
        #expect(await desktop.settleCount == 1)
        #expect(sink.lines.filter { $0.hasPrefix("typed") }.count == 1)
        #expect(sink.lines.contains { $0.hasPrefix("typed 30 characters") })
    }

    @Test func chunksNeverSplitAGraphemeCluster() async {
        let family = "👨‍👩‍👧‍👦", flag = "🇯🇵", accented = "e\u{301}"
        let line = String(repeating: family + flag + accented, count: 5)
        #expect(await !tools().call("type", ["text": .string(line)]).isError)
        let chunks = await typedChunks()
        #expect(chunks.joined() == line)
        #expect(chunks.map(\.count) == [12, 3])
    }

    @Test func aRequestMidTypeStopsAtOnceAndSaysHowFarItGot() async {
        let overlay = overlay
        await desktop.onType { typed in if typed == 1 { await overlay.ask() } }
        let line = String(repeating: "x", count: 79)
        let out = await tools().call("type", ["text": .string(line)])
        #expect(out.isError)
        #expect(text(out) == "Error: Typed 12 of 79 characters, then stopped. waiting for the user's answer")
        #expect(await typedChunks() == [String(repeating: "x", count: 12)])
        #expect(await desktop.settleCount == 0)
        #expect(!sink.lines.contains { $0.hasPrefix("typed 79") })
    }

    @Test func aHoldBeforeTheFirstChunkWaitsThenTypesItAll() async {
        await overlay.pause(true)
        let overlay = overlay
        Task { try? await Task.sleep(for: .milliseconds(40)); await overlay.pause(false) }
        let line = String(repeating: "y", count: 30)
        let out = await tools().call("type", ["text": .string(line)])
        #expect(!out.isError)
        #expect(text(out).hasPrefix("typed 30 characters"))
        #expect(await typedChunks().joined() == line)
        #expect(sink.lines.contains("waited while the user talked"))
    }

    /// A hold that began after a chunk may have begun mid-chunk, with the capture panel swallowing the rest of it: typing
    /// stops there and says so rather than carrying on as if every character landed.
    @Test func aHoldAfterAChunkStopsAndSaysCharactersMayBeMissing() async {
        let overlay = overlay
        await desktop.onType { typed in
            guard typed == 1 else { return }
            await overlay.pause(true)
            Task { try? await Task.sleep(for: .milliseconds(40)); await overlay.pause(false) }
        }
        let out = await tools().call("type", ["text": .string(String(repeating: "y", count: 30))])
        #expect(out.isError)
        #expect(text(out) == "Error: Typed up to 12 of 30 characters before the user started talking; some characters in the last chunk may have been dropped, so check the field before continuing.")
        #expect(await typedChunks() == [String(repeating: "y", count: 12)])
        #expect(await desktop.settleCount == 0)
    }

    @Test func aHoldBetweenChunksPastTheLimitStopsWithTheCount() async {
        let overlay = overlay
        await desktop.onType { typed in if typed == 1 { await overlay.pause(true) } }
        let out = await tools(pauseLimit: .milliseconds(50)).call("type", ["text": .string(String(repeating: "z", count: 30))])
        #expect(out.isError)
        #expect(text(out) == "Error: Typed 12 of 30 characters, then stopped. paused while you talk")
        #expect(await typedChunks().count == 1)
    }

    @Test func aHoldThatTurnsIntoARequestStopsWithTheCount() async {
        let overlay = overlay
        await desktop.onType { typed in
            guard typed == 1 else { return }
            await overlay.pause(true)
            Task { try? await Task.sleep(for: .milliseconds(30)); await overlay.ask() }
        }
        let out = await tools().call("type", ["text": .string(String(repeating: "w", count: 30))])
        #expect(out.isError)
        #expect(text(out) == "Error: Typed 12 of 30 characters, then stopped. waiting for the user's answer")
        #expect(await typedChunks().count == 1)
    }
}
