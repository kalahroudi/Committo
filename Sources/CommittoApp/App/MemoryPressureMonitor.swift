import Foundation
import CommittoCore

/// Turns the system's memory-pressure warnings into `MemoryPressureHub.signal`.
/// Debug builds also respond to `kill -USR2 <pid>`, to try it without `sudo memory_pressure`.
@MainActor
final class MemoryPressureMonitor {
    private let hub = MemoryPressureHub()
    private var sources: [DispatchSourceProtocol] = []

    func start() {
        hub.onPressure { await RepoCounterCache.shared.purge() }
        // Provider API responses (pull requests, CI runs, logs) that URLSession holds on to.
        hub.onPressure { URLCache.shared.removeAllCachedResponses() }
        hub.onPressure { await MainActor.run { for model in WindowManager.shared.allModels { model.releaseMemory() } } }

        watch(DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main))
        #if DEBUG
        signal(SIGUSR2, SIG_IGN)
        watch(DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main))
        #endif
    }

    private func watch(_ source: DispatchSourceProtocol) {
        let hub = hub
        source.setEventHandler {
            Task {
                await hub.signal()
                NSLog("Committo: released caches under memory pressure")
            }
        }
        source.activate()
        sources.append(source)
    }
}
