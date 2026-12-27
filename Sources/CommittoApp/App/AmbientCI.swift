import SwiftUI
import CommittoCore

/// CI across this app and the most active repositories (SPEC §7.9), shared by every window, the popover and the menu-bar icon.
@MainActor @Observable
final class AmbientCI {
    static let shared = AmbientCI()

    private(set) var items: [CIActivity] = []
    var summary: CISummary { CISummary(items) }
    func items(in path: String) -> [CIActivity] { items.filter { $0.repoPath == path } }

    private var hosted: [String: HostedCIWatch.Result] = [:]
    private let watch = HostedCIWatch()
    private let monitor: CIRunMonitor
    private var loop: Task<Void, Never>?

    init(monitor: CIRunMonitor = .shared) { self.monitor = monitor }

    /// `paths` returns the repositories to watch.
    func start(paths: @escaping @MainActor () async -> [String]) {
        monitor.observe { [weak self] in Task { @MainActor in self?.rebuild() } }
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll(await paths())
                try? await Task.sleep(for: .seconds(HostedCIWatch.active / 3))
            }
        }
    }
    func stop() { loop?.cancel(); loop = nil; monitor.observe(nil) }

    func poll(_ paths: [String], eager: Bool = false) async {
        hosted = await watch.refresh(paths, eager: eager)
        rebuild()
    }

    func rebuild() {
        let fresh = CIBoard.items(local: monitor.all, hosted: hosted.mapValues(\.runs), providers: hosted.mapValues(\.provider))
        if fresh != items { items = fresh }
    }
}

extension AppModel {
    /// The most active repositories plus the ones open in a window.
    static func watchedCIPaths() async -> [String] {
        let repos = AppModel.shared.recents
        let counters = CounterModel.shared
        await counters.loadActivity(repos)
        var paths = counters.ranked(repos).prefix(CounterModel.watched).map(\.repo.url.path)
        for model in WindowManager.shared.allModels { if let p = model.current?.url.path, !paths.contains(p) { paths.append(p) } }
        return paths
    }

    /// Opens the CI pane of the run's repository with that run selected.
    func show(_ run: CIActivity) {
        requestedCIRun = run
        pane = .ci
        Task { await open(URL(fileURLWithPath: run.repoPath), show: true) }
    }
}
