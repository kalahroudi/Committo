import Foundation

/// Splits a byte stream into records on a separator byte (newline, NUL, RS ...).
/// Memory is bounded: a record longer than `maxRecord` is cut at the limit and flagged, the rest of it is dropped.
/// `feed` may be called from several threads; records are emitted in feed order, one at a time.
final class RecordSplitter: Sendable {
    private struct Pending { var data = Data(); var truncated = false }
    private let pending = Locked(Pending())
    private let separator: UInt8
    private let maxRecord: Int
    private let emit: @Sendable (Data, Bool) -> Void

    init(separator: UInt8 = 0x0A, maxRecord: Int = 1 << 20, _ emit: @escaping @Sendable (Data, Bool) -> Void) {
        self.separator = separator; self.maxRecord = maxRecord; self.emit = emit
    }

    func feed(_ d: Data) {
        pending.withLock { p in
            var start = d.startIndex
            while let i = d[start...].firstIndex(of: separator) {
                add(d[start..<i], to: &p); flush(&p); start = d.index(after: i)
            }
            add(d[start...], to: &p)
        }
    }

    /// Emits a final record that has no trailing separator.
    func finish() {
        pending.withLock { p in if !p.data.isEmpty || p.truncated { flush(&p) } }
    }

    private func add(_ piece: Data, to p: inout Pending) {
        if p.truncated { return }
        if p.data.count + piece.count > maxRecord { p.data.append(piece.prefix(maxRecord - p.data.count)); p.truncated = true }
        else { p.data.append(piece) }
    }
    private func flush(_ p: inout Pending) {
        emit(p.data, p.truncated)
        p = Pending()
    }
}
