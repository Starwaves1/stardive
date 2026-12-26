import Darwin
import Foundation
import Testing
@testable import StardiveCore

/// Time for a hold and its fakes, which passes only while a test lets it (`advance`, `until`, `run`): what comes before what
/// is the same however late a loaded machine runs it, and no test waits for real.
///
/// All of them run on the main actor. With `.inOrder` nothing they do leaves it, so after enough turns at the back of its queue
/// each is asleep on this clock or done, and time may go to when the next one wakes.
@MainActor
final class VirtualClock {
    struct Stuck: Error, CustomStringConvertible {
        let description: String
    }

    private(set) var now = ContinuousClock.now
    private var sleepers: [(id: Int, due: ContinuousClock.Instant, wake: CheckedContinuation<Void, Never>)] = []
    private var slept = 0

    /// Nothing a hold does takes longer: one that does is waiting for something that never comes.
    static let limit: Duration = .seconds(60)

    var holdClock: HoldClock {
        var clock = HoldClock()
        clock.now = { self.now }
        clock.sleep = { await self.sleep($0) }
        return clock
    }

    /// Like `try? await Task.sleep`: over early once its task is cancelled.
    func sleep(_ duration: Duration) async {
        slept += 1
        let id = slept, due = now + duration
        await withTaskCancellationHandler {
            await withCheckedContinuation { wake in
                if Task.isCancelled { wake.resume() } else { sleepers.append((id, due, wake)) }
            }
        } onCancel: {
            Task { @MainActor in
                guard let index = self.sleepers.firstIndex(where: { $0.id == id }) else { return }
                self.sleepers.remove(at: index).wake.resume()
            }
        }
    }

    func advance(by duration: Duration) async {
        let end = now + duration
        await idle()
        while await wakeNext(by: end) {}
        now = end
    }

    /// Lets time pass until `condition` holds; false if it doesn't within `limit`.
    func until(within limit: Duration = .milliseconds(500), _ condition: () -> Bool) async -> Bool {
        let end = now + limit
        await idle()
        while !condition() {
            guard await wakeNext(by: end) else { return false }
        }
        return true
    }

    /// Lets time pass until `work` is done, and no longer.
    func run<T: Sendable>(_ work: @escaping @MainActor () async -> T) async throws -> T {
        var result: T?
        Task { result = await work() }
        guard await until(within: Self.limit, { result != nil }), let result else {
            throw Stuck(description: "still waiting after \(Self.limit), or for something that never comes")
        }
        return result
    }

    /// Goes to when the first sleeper wakes and lets everything that follows from it happen; false if none wakes by `end`.
    private func wakeNext(by end: ContinuousClock.Instant) async -> Bool {
        guard let index = sleepers.indices.min(by: { (sleepers[$0].due, sleepers[$0].id) < (sleepers[$1].due, sleepers[$1].id) }),
              sleepers[index].due <= end else { return false }
        let next = sleepers.remove(at: index)
        now = max(now, next.due)
        next.wake.resume()
        await idle()
        return true
    }

    /// Far more turns than the longest chain of tasks a hold sets off.
    private func idle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

/// Runs a test's tasks on the main actor alone, one job after the other in the order they came.
///
/// Main-actor code doesn't stay there by itself: a resumed continuation, an awaited `Task.value` and `Task.yield` each go through
/// the global thread pool on their way back, and a loaded machine takes its time over that. The concurrency runtime lets a
/// process decide where the pool's jobs go (swift-concurrency-extras' `withMainSerialExecutor` does the same). Here only the
/// jobs of these tests are kept on the main actor. Their priority, which the tasks they start inherit, tells them apart, so the
/// tests running beside them still have the pool.
struct InOrder: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    /// No other task in the tests or in StardiveCore has it.
    private static let priority = TaskPriority.background

    private typealias Enqueue = @convention(thin) (UnownedJob) -> Void
    private typealias Hook = @convention(thin) (UnownedJob, Enqueue) -> Void

    private static let isHooked: Bool = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_task_enqueueGlobal_hook") else { return false }
        symbol.assumingMemoryBound(to: Hook?.self).pointee = { job, enqueue in
            if job.priority.rawValue == InOrder.priority.rawValue { MainActor.shared.enqueue(job) } else { enqueue(job) }
        }
        return true
    }()

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try #require(Self.isHooked, "the concurrency runtime has no hook for its global executor any more")
        // Awaiting the task's value would raise its priority to this one's.
        try await withoutActuallyEscaping(function) { function in
            let body = Body(function)
            try await withCheckedThrowingContinuation { done in
                Task(priority: Self.priority) {
                    do { done.resume(returning: try await body.run()) } catch { done.resume(throwing: error) }
                }
            }
        }
    }

    /// The test's function, which mustn't outlive `provideScope`: nothing holds on to it once `run` returns, though the task that
    /// called it may take a moment longer to go.
    private final class Body: @unchecked Sendable {
        private var function: (@Sendable () async throws -> Void)?

        init(_ function: @escaping @Sendable () async throws -> Void) { self.function = function }

        func run() async throws {
            let function = function.take()
            try await function?()
        }
    }
}

extension Trait where Self == InOrder {
    static var inOrder: Self { InOrder() }
}

/// A clock for code that does all its waiting itself, one wait after the other: each is over at once, and that much later.
final class SkippingClock: Clock, @unchecked Sendable {
    private(set) var now = ContinuousClock.now
    let minimumResolution: Duration = .zero

    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        now = max(now, deadline)
    }
}

/// Polls for what other threads or processes do. The limit is only how long a failing test takes to say so: a loaded machine can
/// be seconds late.
func eventually(_ limit: Duration = .seconds(30), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while await !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return true
}
