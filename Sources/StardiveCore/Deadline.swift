import Foundation

public enum Deadline {
    public struct Passed: Error, Equatable, CustomStringConvertible {
        public let limit: Duration
        public var description: String { "nothing within \(limit)" }
    }

    /// What `work` returns or throws, or `Passed` after `limit`. Work that ignores cancellation is left behind, not
    /// waited for (a task group would wait), and its late result is dropped.
    public static func run<T: Sendable>(within limit: Duration, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let (results, result) = AsyncThrowingStream<T, Error>.makeStream()
        let working = Task.detached {
            do {
                result.yield(try await work())
                result.finish()
            } catch {
                result.finish(throwing: error)
            }
        }
        let timer = Task.detached {
            try await Task.sleep(for: limit)
            result.finish(throwing: Passed(limit: limit))
        }
        defer {
            working.cancel()
            timer.cancel()
        }
        for try await value in results { return value }
        throw CancellationError()
    }
}
