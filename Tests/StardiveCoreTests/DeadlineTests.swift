import Foundation
import Testing
@testable import StardiveCore

struct DeadlineTests {
    @Test func workInTimeGivesItsValueOrItsError() async throws {
        #expect(try await Deadline.run(within: .seconds(30)) { 7 } == 7)
        await #expect(throws: DesktopError.self) {
            try await Deadline.run(within: .seconds(30)) { throw DesktopError("no displays found") }
        }
    }

    /// A hung capture ignores cancellation, so it must be left behind rather than waited for.
    @Test func workThatNeverReturnsIsLeftBehind() async {
        await #expect(throws: Deadline.Passed(limit: .milliseconds(50))) {
            try await Deadline.run(within: .milliseconds(50)) { await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in } }
        }
    }
}
