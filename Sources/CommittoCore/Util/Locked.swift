import Foundation

/// A value that is only reachable while holding its lock.
///
/// This is the one `@unchecked Sendable` type in CommittoCore and every other shared mutable class keeps its state in
/// one of these, so the classes themselves get checked `Sendable` conformance. It stands in for
/// `Synchronization.Mutex`, which needs macOS 15 (the app supports macOS 14). It is safe because `state` is private
/// and is only touched inside `withLock`, which holds `lock` for the whole access; `LockedTests` hammers it from many
/// threads under the thread sanitizer. When macOS 15 becomes the floor, replace it with `Mutex` and delete this file.
public final class Locked<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    public init(_ initial: State) { state = initial }

    /// Runs `body` with exclusive access to the state. Do not call back into the same `Locked` from `body`.
    @discardableResult
    public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock(); defer { lock.unlock() }
        return try body(&state)
    }
}

extension Locked {
    /// A copy of the current state.
    public var value: State { withLock { $0 } }
}
