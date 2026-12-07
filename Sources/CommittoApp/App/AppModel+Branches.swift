import SwiftUI
import CommittoCore

/// A switch waiting for the user to choose what happens to uncommitted changes.
struct SwitchRequest: Identifiable {
    let id = UUID()
    let preview: SwitchPreview
    var target: SwitchTarget { preview.target }
}

/// New tag, or move an existing one.
struct TagSheetRequest: Identifiable {
    enum Mode { case create, move(Tag) }
    let id = UUID()
    let mode: Mode
    /// Commit the tag goes on (default HEAD).
    var at: String = "HEAD"
}

/// Add a remote, or edit one (rename / URLs).
struct RemoteSheetRequest: Identifiable {
    let id = UUID()
    /// Nil adds a new remote.
    let remote: Remote?
}

extension AppModel {
    // MARK: Switching

    static func switchKey(_ t: SwitchTarget) -> String { "checkout:\(t.localName)" }

    /// Every branch switch goes through here (double-click, menus, ⌘K, remote checkout, Agent Lens, detached HEAD).
    /// A clean working copy switches at once; otherwise the switch sheet asks what happens to the changes.
    func requestSwitch(_ target: SwitchTarget) {
        guard let r = current, !ops.isRunning(Self.switchKey(target)) else { return }
        if status.isClean && !status.isTruncated {
            performSwitch(target, policy: .carry)
            return
        }
        ops.run("switch-preview:\(target.localName)", "Checking changes against \(target.localName)", serial: false, quiet: true) { [weak self] _ in
            let p = try await r.switchPreview(to: target)
            guard let self, self.current?.url == r.url else { return }
            if p.isClean { self.performSwitch(target, policy: .carry) } else { self.switchRequest = SwitchRequest(preview: p) }
        }
    }

    func performSwitch(_ target: SwitchTarget, policy: SwitchPolicy) {
        let name = target.localName
        let success: String? = switch policy {
        case .carry: "On \(name)"
        case .stash: "On \(name). Your changes are in a stash (Branches → Stashes)."
        case .discard: nil
        }
        perform("Switching to \(name)", key: Self.switchKey(target), success: success) { [weak self] r in
            let from = await r.detachedHead() == nil ? (try? await r.currentBranch()) : nil
            do {
                let snap = try await r.switchTo(target, policy: policy)
                guard let snap, let self else { return }
                await MainActor.run { self.postDiscardNotice(snap, now: name, from: from) }
            } catch ResetFlowError.needsDecision {
                // The tree changed since the preview: ask again with fresh facts.
                let p = try await r.switchPreview(to: target)
                await MainActor.run { self?.switchRequest = SwitchRequest(preview: p) }
                throw CancellationError()
            }
        }
    }

    private func postDiscardNotice(_ snap: OperationSnapshot, now: String, from: String?) {
        var actions: [NoticeAction] = []
        if let from, snap.worktreeBackup != nil {
            actions.append(NoticeAction(title: "Go back and restore") { [weak self] in
                self?.perform("Restoring changes on \(from)", key: "restore-switch", success: "Back on \(from) with your changes") { r in
                    try await r.switchTo(.branch(from), policy: .carry)
                    try await r.restore(snap)
                }
            })
        }
        ops.post(Notice(kind: .success, title: "On \(now). The discarded changes are kept in a snapshot",
                        suggestion: "Time Machine keeps the snapshot 30 days.", details: snap.worktreeBackup ?? snap.headBackup, actions: actions))
    }

    // MARK: Detached HEAD

    func saveDetachedHead(as name: String) {
        perform("Saving to \(name)", key: "head-save", success: "Saved as branch \(name)") { try await $0.saveDetachedHead(as: name) }
    }
    func goBackFromDetached() {
        guard let last = detached?.lastBranch else { return }
        requestSwitch(.branch(last))
    }

    // MARK: Remotes and upstream

    func addRemote(_ name: String, url: String, fetch: Bool) {
        perform("Adding \(name)", key: "remote-add", success: "Added remote \(name)") { try await $0.addRemote(name, url: url, fetch: fetch) }
    }

    /// Applies the edits from the remote sheet: rename, then fetch URL, then push URL (nil = same as fetch).
    func editRemote(_ old: Remote, name: String, fetchURL: String, pushURL: String?) {
        perform("Updating \(old.name)", key: "remote:\(old.name)", success: "Updated remote \(name)") { r in
            if name != old.name { try await r.renameRemote(old.name, to: name) }
            if fetchURL != old.fetchURL { try await r.setRemoteURL(name, url: fetchURL) }
            let newPush = pushURL?.isEmpty == false ? pushURL : nil
            let oldPush = old.hasSeparatePushURL ? old.pushURL : nil
            if newPush != oldPush { try await r.setRemoteURL(name, url: newPush, push: true) }
        }
    }

    func removeRemote(_ remote: Remote) {
        perform("Removing \(remote.name)", key: "remote:\(remote.name)", success: "Removed remote \(remote.name)") { try await $0.removeRemote(remote.name) }
    }
    func setPruneOnFetch(_ remote: Remote, _ on: Bool) {
        perform("Updating \(remote.name)", key: "remote:\(remote.name)",
                success: on ? "Fetching \(remote.name) now prunes deleted branches" : "Fetching \(remote.name) keeps deleted branches") { try await $0.setPruneOnFetch(remote.name, on) }
    }
    func fetchRemote(_ remote: Remote) {
        perform("Fetching \(remote.name)", key: "remote-fetch:\(remote.name)", success: "Fetched \(remote.name)", cancellable: true) { try await $0.fetch(remote: remote.name) }
    }
    func setUpstream(_ upstream: String) {
        let b = status.branch
        perform("Tracking \(upstream)", key: "upstream", success: "\(b) now tracks \(upstream)") { try await $0.setUpstream(upstream) }
    }
    func unsetUpstream() {
        let b = status.branch
        perform("Removing upstream", key: "upstream", success: "\(b) no longer tracks a remote branch") { try await $0.unsetUpstream() }
    }

    // MARK: Tags

    func createTag(_ name: String, at ref: String, message: String?, sign: Bool, pushTo remote: String?) {
        perform("Tagging \(name)", key: "tag", success: remote.map { "Tagged \(name) and pushed it to \($0)" } ?? "Tagged \(name)") { r in
            try await r.createTag(name, at: ref, message: message, sign: sign)
            if let remote { try await r.pushTag(name, remote: remote) }
        }
    }

    /// Moves the tag locally, then (when it was pushed) replaces it on each remote that has it, leased on what was reviewed.
    func moveTag(_ tag: Tag, to ref: String, message: String?, sign: Bool, rewrite remotes: [TagOnRemote]) {
        let names = remotes.map(\.remote).joined(separator: ", ")
        perform("Moving \(tag.name)", key: "tag:\(tag.name)",
                success: remotes.isEmpty ? "Moved \(tag.name)" : "Moved \(tag.name) here and on \(names)") { r in
            try await r.moveTag(tag.name, to: ref, message: message, sign: sign)
            for t in remotes { try await r.forcePushTag(tag.name, remote: t.remote, expected: t.object) }
        }
    }
}
