import Foundation

/// What to let go of when the system runs short of memory (design/QUALITY.md, "Memory pressure").
///
/// Owners of rebuildable data register a handler; the app calls `signal` from its memory-pressure source. A handler
/// drops only what can be read again (from git, disk or the provider), never anything the user typed or chose.
public final class MemoryPressureHub: Sendable {
    public typealias Release = @Sendable () async -> Void
    private let handlers = Locked<[Release]>([])

    public init() {}

    public func onPressure(_ release: @escaping Release) { handlers.withLock { $0.append(release) } }

    /// Runs every handler, one after another, and returns when all have released.
    public func signal() async {
        for release in handlers.value { await release() }
    }
}
