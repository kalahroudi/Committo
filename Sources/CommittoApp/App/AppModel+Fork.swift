import SwiftUI
import CommittoCore

/// Which fork sheet is open.
enum ForkSheetMode: String, Identifiable {
    /// Fork a repository on a provider account, clone the fork, add the original as `upstream`.
    case fork
    /// The open repository already is a fork: add the original as `upstream`.
    case addUpstream
    /// Bring the default branch level with `upstream` (preview first) and push it to `origin`.
    case sync
    var id: String { rawValue }
}

private struct MissingToken: LocalizedError { let message: String; var errorDescription: String? { message } }

extension AppModel {
    /// Accounts whose provider can fork through its API.
    var forkAccounts: [Account] { accounts.filter { $0.provider == .github || $0.provider == .gitlab } }

    /// Fork on the provider, wait for it, clone the fork into `parent`, then add `upstreamURL` as `upstream` and open it.
    func forkAndClone(source: String, upstreamURL: String, account: Account, options: ForkOptions, parent: URL, cloneOptions: CloneOptions) {
        ops.run("fork:\(source)", "Forking \(source)", serial: false, cancellable: true) { [weak self] a in
            a.detail = "Asking \(account.provider.displayName) to fork"
            guard let token = await AccountStore.shared.resolveToken(for: account),
                  let provider = Providers.make(for: account, token: token) else {
                throw MissingToken(message: "No token for \(account.username) on \(account.host). Sign in again in Settings → Accounts.")
            }
            let fork = try await provider.fork(repo: source, options: options)
            a.detail = "Waiting for \(fork.fullName) to be ready"
            try await Fork.waitUntilReady(fork.fullName) { try await provider.isForkReady(fullName: fork.fullName) }

            let name = fork.fullName.split(separator: "/").last.map(String.init) ?? "fork"
            let dest = parent.appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            a.detail = "Cloning \(fork.fullName)"; a.progress = 0
            for try await event in Clone.run(fork.cloneURL, into: dest, options: cloneOptions) {
                if case .progress(let line) = event, let p = GitProgress.parse(line) { a.progress = p.fraction; a.detail = "Cloning: \(p.phase)" }
            }
            a.detail = "Adding upstream"; a.progress = nil
            let repo = GitRepository(url: dest)
            let branch = try await repo.configureFork(upstreamURL: upstreamURL)
            self?.ops.post(Notice(kind: .success, title: "Forked \(source) as \(fork.fullName)",
                                  suggestion: "\(branch) pulls from upstream and pushes to your fork. Use Sync with upstream to catch up later."))
            await self?.open(dest, show: true)
        }
    }

    /// Adds `upstream` to the open repository and makes its default branch pull from it.
    func addUpstream(_ url: String) {
        perform("Adding upstream", key: "fork-upstream") { [weak self] r in
            let branch = try await r.configureFork(upstreamURL: url)
            await MainActor.run {
                self?.ops.post(Notice(kind: .success, title: "Added upstream",
                                      suggestion: "\(branch) now pulls from upstream and still pushes to origin."))
            }
        }
    }

    /// Runs the sync the user chose in the preview. History-moving strategies save a backup ref first and push with a lease.
    func syncFork(strategy: ForkSyncStrategy, push: Bool, preview: ForkSyncPreview) {
        perform("Syncing with upstream", key: "fork-sync", cancellable: true) { [weak self] r in
            let result = try await r.syncFork(strategy: strategy, push: push)
            let moved = result.before != result.after
            await MainActor.run {
                self?.ops.post(Notice(kind: .success,
                                      title: moved ? "\(preview.branch) is level with \(preview.upstreamRef)" : "\(preview.branch) was already up to date",
                                      suggestion: result.pushed ? "Pushed to origin." : (push ? nil : "Not pushed: origin is unchanged."),
                                      details: result.backupRef.map { "Backup of the old tip saved as \($0). Restore it from Time Machine." }))
            }
        }
    }
}
