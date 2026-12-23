import Foundation

/// How often a call reopens its mic before giving up. Opening it isn't proof that it works: a recognizer can fail again
/// moments later, so failures add up until the user is heard or listening has lasted `healthyAfter`.
public struct CallReconnects: Sendable, Equatable {
    public static let limit = 4
    public static let healthyAfter: Duration = .seconds(10)

    private var used = 0

    public init() {}

    /// The number of the reconnect to make now, from 1; nil once `limit` have been used up and the call should end.
    public mutating func next() -> Int? {
        guard used < Self.limit else { return nil }
        used += 1
        return used
    }

    /// Listening works: the next trouble starts counting afresh.
    public mutating func healthy() { used = 0 }
}
