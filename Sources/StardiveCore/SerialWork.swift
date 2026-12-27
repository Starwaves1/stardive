/// Runs async work one piece at a time, in the order it was asked for. A caller that arrives while another's work is
/// under way waits for it, then finds what that work left behind.
public actor SerialWork {
    private var last: Task<Void, Never>?

    public init() {}

    public func run(_ work: @escaping @Sendable () async throws -> Void) async throws {
        let before = last
        let task = Task {
            await before?.value
            try await work()
        }
        last = Task { _ = await task.result }
        try await task.value
    }
}
