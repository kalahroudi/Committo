import SwiftUI
import CommittoCore

/// One user-visible job: a git command, a clone, a scan. Every button that starts work maps to one.
@MainActor @Observable
final class Activity: Identifiable {
    enum State: Equatable { case queued, running, finished }
    let id = UUID()
    /// Identifies the action ("push", "stage:src/a.swift"); a second click while it runs is ignored.
    let key: String
    var title: String
    var detail = ""
    /// 0…1, or nil for "working, no estimate".
    var progress: Double?
    var state: State = .queued
    let cancellable: Bool
    let quiet: Bool
    let created = Date()
    var started: Date?
    fileprivate var task: Task<Void, Never>?

    init(key: String, title: String, cancellable: Bool, quiet: Bool) {
        self.key = key; self.title = title; self.cancellable = cancellable; self.quiet = quiet
    }
    func cancel() { task?.cancel() }
}

struct Notice: Identifiable, Equatable {
    enum Kind { case success, info, error }
    let id = UUID()
    let kind: Kind
    let title: String
    var suggestion: String? = nil
    var details: String? = nil
    /// Buttons that act on the notice directly ("Push with lease…"). A notice with actions stays until dismissed.
    var actions: [NoticeAction] = []
    static func == (a: Notice, b: Notice) -> Bool { a.id == b.id }
}

struct NoticeAction: Identifiable {
    let id = UUID()
    let title: String
    let run: @MainActor () -> Void
}

/// Thrown from an operation to show a specific notice (with actions) instead of the generic explained error.
struct NoticeError: Error { let notice: Notice }

/// Runs, tracks and reports every operation. Writes to a repository are queued one at a time, so
/// two clicks can never race on the index lock, and the UI always knows what is happening.
@MainActor @Observable
final class OperationCenter {
    private(set) var activities: [Activity] = []
    private(set) var notices: [Notice] = []
    private var writeTail: Task<Void, Never>?

    var current: Activity? { activities.first { $0.state == .running && !$0.quiet } ?? activities.first { $0.state == .running } }
    var visible: [Activity] { activities.filter { !$0.quiet || $0.state == .running } }
    var queuedCount: Int { activities.filter { $0.state == .queued }.count }
    var isBusy: Bool { activities.contains { !$0.quiet } }

    func isRunning(_ key: String) -> Bool { activities.contains { $0.key == key } }
    func activity(_ key: String) -> Activity? { activities.first { $0.key == key } }
    /// Any running activity whose key starts with `prefix` (e.g. "stage:" for per-file buttons).
    func isRunning(prefix: String) -> Bool { activities.contains { $0.key.hasPrefix(prefix) } }

    /// Starts `work` unless an activity with the same key is already queued or running.
    /// - serial: wait for earlier repository writes to finish first (default; reads pass false).
    /// - success: a notice to show when it completes (nil = silent; the UI state change is the feedback).
    @discardableResult
    func run(_ key: String, _ title: String, serial: Bool = true, cancellable: Bool = false, quiet: Bool = false,
             success: String? = nil, onSuccess: (@MainActor () -> Void)? = nil, onFinish: (@MainActor () async -> Void)? = nil,
             _ work: @escaping @MainActor (Activity) async throws -> Void) -> Activity? {
        guard !isRunning(key) else { return nil }
        let a = Activity(key: key, title: title, cancellable: cancellable, quiet: quiet)
        activities.append(a)
        let previous = serial ? writeTail : nil
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            a.state = .running; a.started = Date()
            do {
                try Task.checkCancellation()
                try await work(a)
                onSuccess?()
                if let success { self.post(Notice(kind: .success, title: success)) }
            } catch let e as NoticeError {
                self.post(e.notice)
            } catch is CancellationError {
                if !a.quiet { self.post(Notice(kind: .info, title: "\(a.title) cancelled")) }
            } catch {
                let e = GitErrorExplainer.explain(error)
                self.post(Notice(kind: .error, title: e.title, suggestion: e.suggestion, details: e.details))
            }
            a.state = .finished
            self.activities.removeAll { $0.id == a.id }
            await onFinish?()
        }
        a.task = task
        if serial { writeTail = task }
        return a
    }

    func cancelAll() { activities.forEach { $0.cancel() } }

    func post(_ n: Notice) {
        // Collapse an identical notice instead of stacking copies.
        notices.removeAll { $0.title == n.title && $0.kind == n.kind }
        notices.append(n)
        if notices.count > 4 { notices.removeFirst(notices.count - 4) }
        if n.kind != .error && n.actions.isEmpty {
            let id = n.id
            Task { [weak self] in try? await Task.sleep(for: .seconds(n.kind == .success ? 3.5 : 5)); self?.dismiss(id) }
        }
    }
    func dismiss(_ id: UUID) { notices.removeAll { $0.id == id } }
}
