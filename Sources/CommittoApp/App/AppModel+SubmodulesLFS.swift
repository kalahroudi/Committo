import SwiftUI
import AppKit
import CommittoCore

/// Track-pattern sheet request.
struct LFSTrackRequest: Identifiable {
    let id = UUID()
    var pattern = ""
}

extension AppModel {
    // MARK: Submodules

    static func submoduleKey(_ path: String?) -> String { path.map { "submodule:\($0)" } ?? "submodules" }

    /// Init and update (recursive) one submodule, or all when `paths` is nil, in the activity bar with per-submodule
    /// progress. Failures are collected into one notice; the rest still update.
    func updateSubmodules(_ paths: [String]? = nil) {
        guard let r = current else { return }
        let one = paths?.count == 1 ? paths?.first : nil
        let label = one.map { "Updating submodule \($0)" } ?? "Updating submodules"
        ops.run(Self.submoduleKey(one), label, cancellable: true,
                onFinish: { [weak self] in await self?.refresh() }) { [weak self] a in
            var failed: [SubmoduleResult] = [], done = 0
            for try await e in r.updateSubmodules(paths: paths) {
                switch e {
                case .started(let p, let i, let n): a.detail = n > 1 ? "\(p) (\(i + 1) of \(n))" : p; a.progress = n > 0 ? Double(i) / Double(n) : nil
                case .output(let line):
                    if let p = GitProgress.parse(line) { a.detail = p.phase } else if line.hasPrefix("Cloning into") || line.hasPrefix("Submodule path") { a.detail = String(line.prefix(80)) }
                case .finished(let res): done += 1; if !res.ok { failed.append(res) }
                }
            }
            a.progress = 1
            guard let self else { return }
            if failed.isEmpty {
                self.ops.post(Notice(kind: .success, title: done == 1 ? "Submodule updated" : "\(done) submodules updated"))
            } else {
                let names = failed.map(\.path)
                throw NoticeError(notice: Notice(kind: .error,
                    title: failed.count == 1 ? "Submodule \(names[0]) couldn't be updated" : "\(failed.count) submodules couldn't be updated",
                    suggestion: "Check the URL and your access to it. If its URL changed in .gitmodules, Sync URLs first.",
                    details: failed.map { "\($0.path): \($0.error ?? "")" }.joined(separator: "\n\n"),
                    actions: [NoticeAction(title: "Retry") { [weak self] in self?.updateSubmodules(names) },
                              NoticeAction(title: "Sync URLs") { [weak self] in self?.syncSubmodules(names) }]))
            }
        }
    }

    func syncSubmodules(_ paths: [String] = []) {
        perform(paths.count == 1 ? "Syncing URL of \(paths[0])" : "Syncing submodule URLs", key: "submodule-sync",
                success: "Submodule URLs now match .gitmodules") { try await $0.syncSubmodules(paths: paths) }
    }

    func openSubmodule(_ s: Submodule) {
        guard let r = current else { return }
        Task { await open(r.submoduleURL(s)) }
    }
    func revealSubmodule(_ s: Submodule) { if let r = current { reveal(r.submoduleURL(s)) } }

    // MARK: Git LFS

    func lfsTrack(_ pattern: String, lockable: Bool) {
        let p = pattern.trimmingCharacters(in: .whitespaces)
        perform("Tracking \(p) with LFS", key: "lfs-track", onSuccess: { [weak self] in
            self?.ops.post(Notice(kind: .success, title: "New \(p) files now go to LFS",
                                  suggestion: "Commit .gitattributes to share this. Files committed before keep their history; new commits store them in LFS."))
        }) { try await $0.lfsTrack(p, lockable: lockable) }
    }

    func lfsUntrack(_ p: LFSPattern) {
        perform("Untracking \(p.pattern)", key: "lfs-untrack:\(p.id)", success: "\(p.pattern) no longer goes to LFS (commit \(p.file) to share)") {
            try await $0.lfsUntrack(p)
        }
    }

    func lfsSetUp() {
        perform("Setting up Git LFS", key: "lfs-setup", success: "Git LFS is set up for this repository") { try await $0.lfsSetUp() }
    }

    /// Downloads LFS objects that are still pointer files (`git lfs pull`), with per-file progress.
    func lfsDownloadMissing(include: [String] = []) {
        guard let r = current else { return }
        let missing = lfs?.missing.count ?? 0
        ops.run("lfs-pull", missing > 0 ? "Downloading \(missing) LFS file\(missing == 1 ? "" : "s")" : "Downloading LFS files", cancellable: true,
                success: "LFS files downloaded", onFinish: { [weak self] in await self?.refresh() }) { a in
            for try await p in r.lfsDownload(include: include) {
                a.progress = p.fraction; a.detail = "\(p.file) of \(p.files): \((p.name as NSString).lastPathComponent)"
            }
            a.progress = 1
        }
    }

    /// Reads locks from the server. `silent` (automatic loads) keeps a failure out of the notices; the button shows it.
    func loadLFSLocks(silent: Bool = false) {
        guard let r = current, GitLFS.isInstalled else { return }
        ops.run("lfs-locks", "Reading LFS locks", serial: false, quiet: true) { [weak self] _ in
            do {
                let locks = try await r.lfsLocks()
                if self?.current?.url == r.url { self?.lfsLocks = locks }
            } catch where silent && !(error is CancellationError) {}
        }
    }

    func lfsLock(_ path: String) {
        perform("Locking \(path)", key: "lfs-lock:\(path)", success: "Locked \(path)", onSuccess: { [weak self] in self?.loadLFSLocks() }) {
            try await $0.lfsLock(path)
        }
    }

    func lfsUnlock(_ l: LFSLock, force: Bool) {
        perform(force ? "Breaking lock on \(l.path)" : "Unlocking \(l.path)", key: "lfs-lock:\(l.path)",
                success: force ? "Broke \(l.owner)'s lock on \(l.path)" : "Unlocked \(l.path)", onSuccess: { [weak self] in self?.loadLFSLocks() }) {
            try await $0.lfsUnlock(l, force: force)
        }
    }

    /// Picks a file in the repository (Finder) and locks it.
    func pickFileToLock() {
        guard let r = current else { return }
        let p = NSOpenPanel(); p.canChooseFiles = true; p.canChooseDirectories = false; p.directoryURL = r.url
        p.message = "Choose a file in \(r.name) to lock on the LFS server"; p.prompt = "Lock"
        guard p.runModal() == .OK, let u = p.url?.standardizedFileURL else { return }
        let base = r.url.standardizedFileURL.path + "/"
        guard u.path.hasPrefix(base) else {
            ops.post(Notice(kind: .error, title: "That file isn't in \(r.name)", suggestion: "Choose a file inside the repository folder."))
            return
        }
        lfsLock(String(u.path.dropFirst(base.count)))
    }

    /// After a clone of an LFS repository: offer the install when git-lfs is missing, and for an on-demand clone say
    /// how much is waiting on the server before anything is downloaded.
    func offerLFSAfterClone(_ r: GitRepository, installed: Bool, mode: LFSMode) async {
        guard installed else {
            let hint = LFSInstallHint.current()
            ops.post(Notice(kind: .info, title: "\(r.name) uses Git LFS, but git-lfs isn't installed",
                            suggestion: "Big files are small pointer files until you install it (\(hint.commandText)). Don't commit them as they are.",
                            actions: hint.command == nil ? [NoticeAction(title: "Copy Command") { [weak self] in self?.copyToPasteboard(hint.commandText) }]
                                                         : [NoticeAction(title: "Install git-lfs") { [weak self] in self?.installGitLFS() }]))
            return
        }
        guard mode != .now, current?.url == r.url else { return }
        let o = await r.lfsOverview()
        guard !o.missing.isEmpty, current?.url == r.url else { return }
        let size = o.missingBytes > 0 ? " (\(ByteCountFormatter.string(fromByteCount: o.missingBytes, countStyle: .file)))" : ""
        ops.post(Notice(kind: .info, title: "\(o.missing.count) LFS file\(o.missing.count == 1 ? "" : "s")\(size) not downloaded yet",
                        suggestion: "They are pointer files for now. Download them now, or later from Branches › Git LFS.",
                        actions: [NoticeAction(title: "Download \(size.isEmpty ? "Now" : size.trimmingCharacters(in: CharacterSet(charactersIn: " ()")))") { [weak self] in self?.lfsDownloadMissing() }]))
    }

    /// Installs git-lfs with Homebrew in the activity bar, then sets it up for this repository.
    func installGitLFS() {
        let hint = LFSInstallHint.current()
        guard hint.command != nil else { copyToPasteboard(hint.commandText); ops.post(Notice(kind: .info, title: "Install command copied", suggestion: "Paste it into Terminal: \(hint.commandText)")); return }
        ops.run("lfs-install", "Installing git-lfs with Homebrew", serial: false, cancellable: true,
                onFinish: { [weak self] in await self?.refresh() }) { [weak self] a in
            var tail: [String] = []
            do {
                for try await line in GitLFS.install(hint) { a.detail = String(line.prefix(80)); tail.append(line); if tail.count > 30 { tail.removeFirst() } }
            } catch is CancellationError { throw CancellationError() }
            catch {
                throw NoticeError(notice: Notice(kind: .error, title: "Homebrew couldn't install git-lfs",
                    suggestion: "Run \(hint.commandText) in Terminal, or download it from \(LFSInstallHint.downloadPage).", details: tail.joined(separator: "\n")))
            }
            guard let self else { return }
            if GitLFS.isInstalled, let r = self.current { try? await r.lfsSetUp() }
            self.ops.post(Notice(kind: .success, title: GitLFS.isInstalled ? "git-lfs installed and set up for this repository" : "Homebrew finished, but git-lfs isn't on the PATH yet"))
        }
    }
}
