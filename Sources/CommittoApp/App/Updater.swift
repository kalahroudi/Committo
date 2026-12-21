import SwiftUI
import AppKit
import Sparkle
import CommittoCore

/// Sparkle 2 wrapper (SPEC §12). Policy lives in `CommittoCore.UpdatePolicy` / `UpdateSafety`; this file only wires it to Sparkle.
/// Sparkle verifies the EdDSA signature of every archive itself; we add the downgrade, channel and "safe to update now" gates.
@MainActor @Observable
final class UpdateModel: NSObject, SPUUpdaterDelegate {
    static let shared = UpdateModel()

    var state: UpdateStatus.State = .idle
    var available: String?
    var notesURL: String?
    var releaseNotes: String?
    var reasons: [String] = []
    var lastError: String?
    var lastCheck: Date? = UserDefaults.standard.object(forKey: "updateLastCheck") as? Date

    var settings = UpdateModel.loadSettings() { didSet { persist(); apply() } }

    private var controller: SPUStandardUpdaterController?
    private var postponed: (() -> Void)?
    private var installNow: (() -> Void)?
    private var poll: Task<Void, Never>?

    /// Supplied by the app delegate: what is going on in every window.
    var activity: () async -> UpdateActivity = { UpdateActivity() }

    var currentVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0" }
    /// Sparkle needs a real bundle, a feed we have not left as a placeholder, and a public EdDSA key.
    var configuration: String? {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return "Running outside an app bundle" }
        guard UpdateFeed.isConfigured(feedURL) else { return "No update feed is configured in this build (see docs/RELEASE.md)" }
        guard let k = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String, !k.isEmpty, !k.hasPrefix("TODO") else { return "No update signing key is set in this build (see docs/RELEASE.md)" }
        return nil
    }
    var feedURL: String { UserDefaults.standard.string(forKey: "updateFeedURL") ?? (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String) ?? UpdateFeed.defaultURL }
    var isReady: Bool { configuration == nil }
    var bannerVisible: Bool { state == .available || state == .downloading || state == .ready || state == .blocked }

    func start() {
        guard controller == nil, configuration == nil else { if let c = configuration { state = .notConfigured; lastError = c }; return }
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        apply()
        controller?.startUpdater()   // checks on launch, then every `updateCheckInterval`
        poll = Task { [weak self] in   // a postponed relaunch resumes as soon as the app is quiet
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(5)); await self?.releasePostponedIfSafe() }
        }
    }

    private func apply() {
        guard let u = controller?.updater else { return }
        u.automaticallyChecksForUpdates = settings.checkAutomatically
        u.automaticallyDownloadsUpdates = settings.downloadInBackground
        u.updateCheckInterval = UpdatePolicy.checkInterval
    }

    // MARK: Actions

    func checkNow() {
        guard let c = controller else { state = .notConfigured; return }
        state = .idle; lastError = nil; c.checkForUpdates(nil)
    }

    /// Installs when nothing is in flight; otherwise says why not and does nothing.
    @discardableResult func installIfSafe() async -> UpdateStatus {
        let safety = UpdateSafety.assess(await activity())
        guard safety.isSafe else { reasons = safety.reasons; state = .blocked; return status }
        reasons = []
        if let go = installNow { installNow = nil; go() } else { checkNow() }   // no download yet: Sparkle's own window takes over
        return status
    }

    var status: UpdateStatus { UpdateStatus(state: state, current: currentVersion, available: available, notesURL: notesURL, reasons: reasons) }

    private func releasePostponedIfSafe() async {
        guard let go = postponed else { return }
        if UpdateSafety.assess(await activity()).isSafe { postponed = nil; reasons = []; go() }
    }

    // MARK: SPUUpdaterDelegate

    nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        (UpdateChannel(rawValue: UserDefaults.standard.string(forKey: "updateChannel") ?? "") ?? .stable).sparkleChannels
    }
    nonisolated func feedURLString(for updater: SPUUpdater) -> String? { UserDefaults.standard.string(forKey: "updateFeedURL") }

    nonisolated func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        Task { @MainActor in lastCheck = Date(); UserDefaults.standard.set(lastCheck, forKey: "updateLastCheck") }
    }
    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let v = item.displayVersionString, notes = item.releaseNotesURL?.absoluteString, ch = item.channel
        Task { @MainActor in
            // Downgrades and surprise pre-releases are refused here as well as by Sparkle's version comparator.
            guard let cur = AppVersion(currentVersion), let new = AppVersion(v),
                  UpdatePolicy.mayInstall(AppcastItem(shortVersion: v, channel: ch), over: cur, channel: settings.channel), new > cur else { return }
            available = v; notesURL = notes; releaseNotes = item.itemDescription; state = settings.downloadInBackground ? .downloading : .available
        }
    }
    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) { Task { @MainActor in state = .idle; available = nil } }
    nonisolated func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) { Task { @MainActor in state = .ready } }
    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: Error) { Task { @MainActor in lastError = error.localizedDescription } }

    /// Install on quit: keep the block for the banner's "Install & relaunch".
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock: @escaping () -> Void) -> Bool {
        nonisolated(unsafe) let block = immediateInstallationBlock
        Task { @MainActor in
            installNow = block; state = .ready
            if settings.installWithoutAsking, UpdateSafety.assess(await activity()).isSafe { installNow = nil; block() }
        }
        return true
    }

    /// Sparkle is about to relaunch: always take the handler, then run it only once nothing is in flight.
    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        nonisolated(unsafe) let block = installHandler
        Task { @MainActor in
            postponed = block
            let s = UpdateSafety.assess(await activity())
            if s.isSafe { await releasePostponedIfSafe() } else { reasons = s.reasons; state = .blocked }
        }
        return true
    }

    // MARK: Settings storage

    private static func loadSettings() -> UpdateSettings {
        var s = UpdateSettings(); let d = UserDefaults.standard
        if d.object(forKey: "updateAuto") != nil { s.checkAutomatically = d.bool(forKey: "updateAuto") }
        if d.object(forKey: "updateDownload") != nil { s.downloadInBackground = d.bool(forKey: "updateDownload") }
        s.installWithoutAsking = d.bool(forKey: "updateInstallWithoutAsking")
        s.channel = UpdateChannel(rawValue: d.string(forKey: "updateChannel") ?? "") ?? .stable
        return s
    }
    private func persist() {
        let d = UserDefaults.standard
        d.set(settings.checkAutomatically, forKey: "updateAuto"); d.set(settings.downloadInBackground, forKey: "updateDownload")
        d.set(settings.installWithoutAsking, forKey: "updateInstallWithoutAsking"); d.set(settings.channel.rawValue, forKey: "updateChannel")
    }
}

/// The MCP actions `update_check` / `update_install` talk to Sparkle through this.
struct AppUpdateService: UpdateService {
    func check() async -> UpdateStatus {
        await MainActor.run { let m = UpdateModel.shared; m.checkNow(); return m.state == .notConfigured ? UpdateStatus(state: .notConfigured, current: m.currentVersion) : m.status }
    }
    func install() async -> UpdateStatus { await UpdateModel.shared.installIfSafe() }
}

extension WindowManager {
    /// Everything the safe-to-update check looks at, across every window.
    func updateActivity() async -> UpdateActivity {
        var a = UpdateActivity()
        for m in allModels {
            if m.agentRun.running { a.agentRunActive = true }
            a.runningAgents += m.lens.filter(\.isLive).count
            for s in m.recents.prefix(30) {
                let r = GitRepository(url: s.repo.url)
                if let op = await r.operationInProgress() { a.operations[s.repo.name] = op }
            }
            if let r = m.current, let op = await r.operationInProgress() { a.operations[r.name] = op }
            for act in m.ops.activities where act.state == .running && !act.quiet { a.activeJobs.append(act.title) }
        }
        return a
    }
}
