import Foundation
import Testing

/// Ends the test run, naming the test, when one is still going after a minute. `.timeLimit` can't: it cancels the test and then
/// waits for it, and a thread stuck in `NSLock.lock()` never hears about it, so the run (and the build lock it holds) hangs.
struct DeadlockLimit: SuiteTrait, TestTrait, TestScoping {
    static let seconds = 60
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        // On a queue of its own, so stuck threads elsewhere can't hold it up.
        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "deadlock-limit"))
        watchdog.setEventHandler { fatalError("\(test.name) is still running after \(Self.seconds) s: a deadlock?") }
        watchdog.schedule(deadline: .now() + .seconds(Self.seconds))
        watchdog.resume()
        defer { watchdog.cancel() }
        try await function()
    }
}

extension Trait where Self == DeadlockLimit {
    static var deadlockLimit: Self { Self() }
}
