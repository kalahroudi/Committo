import Foundation
import CommittoCore

/// Identity profiles and hooks for the current repository.
extension AppModel {
    /// The saved profile this repository already uses.
    var currentProfile: IdentityProfile? { identity.flatMap { profiles.current(for: $0) } }

    /// A profile whose match text fits this repository's remotes or folder, when the repository doesn't use it yet.
    var suggestedProfile: IdentityProfile? {
        guard let r = current else { return nil }
        let s = profiles.suggestion(remoteURLs: remotes.flatMap { [$0.fetchURL, $0.pushURL] }, path: r.url.path)
        return s?.id == currentProfile?.id ? nil : s
    }

    func showRepoSetup(afterDismiss: Bool = false) {
        guard afterDismiss else { showRepoSetup = true; return }
        afterPalette { self.showRepoSetup = true }
    }

    func applyProfile(_ p: IdentityProfile) {
        perform("Using \(p.label) here", key: "identity", success: "Commits here are now by \(p.name) <\(p.email)>") { try await $0.apply(p) }
    }

    func useGlobalIdentity() {
        perform("Using the global identity", key: "identity", success: "This repository uses your global name, email and signing again") {
            try await $0.clearLocalIdentity()
        }
    }

    func setHook(_ name: String, enabled: Bool) {
        perform(enabled ? "Turning \(name) on" : "Turning \(name) off", key: "hook:\(name)",
                success: enabled ? "\(name) runs again" : "\(name) is off (renamed to \(name).disabled)") { try await $0.setHook(name, enabled: enabled) }
    }

    func saveProfile(_ p: IdentityProfile) { profiles.upsert(p) }

    func deleteProfile(_ p: IdentityProfile) {
        profiles.remove(p.id)
        ops.post(Notice(kind: .info, title: "Profile “\(p.label)” deleted",
                        details: "Repositories that used it keep their name, email and signing settings.",
                        actions: [NoticeAction(title: "Undo") { [weak self] in self?.profiles.upsert(p) }]))
    }
}
