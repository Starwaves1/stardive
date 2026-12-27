import Foundation

/// A fresh path in the temporary directory, removed with everything under it when the last reference goes. Nothing is created there.
/// Hold it in a suite's stored property, which outlives the test; in a test body, `defer` the removal instead: Swift may release a
/// local right after its last use.
final class TemporaryPath: Sendable {
    let url = FileManager.default.temporaryDirectory.appending(path: "stardive-tests-\(UUID().uuidString)")

    deinit { try? FileManager.default.removeItem(at: url) }
}
