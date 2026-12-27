import Testing
@testable import StardiveCore

/// How the settle stream's starts and stops take turns: `ChangeWatcher` itself needs a real display.
struct SerialWorkTests {
    /// A stand-in for the stream: starting takes a while, and a caller that finds it running leaves it alone.
    actor Stream {
        var starts = 0
        var running = false
        var starting = 0
        var mostAtOnce = 0

        func start() async {
            if running { return }
            starting += 1
            mostAtOnce = max(mostAtOnce, starting)
            try? await Task.sleep(for: .milliseconds(20))
            starting -= 1
            starts += 1
            running = true
        }
    }

    @Test func callersDuringAStartShareIt() async throws {
        let (work, stream) = (SerialWork(), Stream())
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 { group.addTask { try await work.run { await stream.start() } } }
            try await group.waitForAll()
        }
        #expect(await stream.starts == 1)
        #expect(await stream.mostAtOnce == 1)
    }

    @Test func aFailureReachesOnlyItsOwnCaller() async throws {
        let (work, stream) = (SerialWork(), Stream())
        let failed = Task { try await work.run { throw DesktopError("no display") } }
        try await work.run { await stream.start() }
        await #expect(throws: DesktopError.self) { try await failed.value }
        #expect(await stream.starts == 1)
    }
}
