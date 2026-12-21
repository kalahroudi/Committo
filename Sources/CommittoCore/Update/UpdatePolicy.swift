import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// MARK: Versions (SPEC §12)

/// A dotted version with an optional pre-release tag: `0.2.0`, `1.0.0-beta.2`. A pre-release sorts below its release.
public struct AppVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let numbers: [Int]
    public let pre: [String]
    public var description: String { numbers.map(String.init).joined(separator: ".") + (pre.isEmpty ? "" : "-" + pre.joined(separator: ".")) }
    public var isPrerelease: Bool { !pre.isEmpty }

    public init?(_ text: String) {
        var s = text.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        let parts = s.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let core = parts.first, !core.isEmpty else { return nil }
        var nums: [Int] = []
        for p in core.split(separator: ".", omittingEmptySubsequences: false) {
            guard !p.isEmpty, p.count <= 9, p.allSatisfy(\.isASCII), p.allSatisfy(\.isNumber), let n = Int(p) else { return nil }
            nums.append(n)
        }
        guard nums.count <= 6 else { return nil }
        numbers = nums
        if parts.count == 2 {
            let ids = parts[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !ids.isEmpty, ids.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }) else { return nil }
            pre = ids
        } else { pre = [] }
    }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        let n = max(a.numbers.count, b.numbers.count)
        for i in 0..<n {
            let x = i < a.numbers.count ? a.numbers[i] : 0, y = i < b.numbers.count ? b.numbers[i] : 0
            if x != y { return x < y }
        }
        if a.pre.isEmpty != b.pre.isEmpty { return !a.pre.isEmpty }   // 1.0.0-beta < 1.0.0
        for (x, y) in zip(a.pre, b.pre) where x != y {
            switch (Int(x), Int(y)) {
            case let (i?, j?): return i < j
            case (_?, nil): return true            // numeric ids sort below text ids (semver)
            case (nil, _?): return false
            default: return x < y
            }
        }
        return a.pre.count < b.pre.count
    }
}

public enum UpdateChannel: String, Codable, Sendable, CaseIterable {
    case stable, beta
    public var label: String { self == .stable ? "Stable" : "Beta" }
    /// Sparkle's `allowedChannels`: stable items carry no channel tag, so stable users see only those.
    public var sparkleChannels: Set<String> { self == .beta ? ["beta"] : [] }
    public func accepts(itemChannel: String?) -> Bool {
        guard let c = itemChannel, !c.isEmpty else { return true }
        return self == .beta && c == "beta"
    }
}

// MARK: Appcast

public struct AppcastItem: Sendable, Equatable {
    public var title = ""
    public var build = ""                 // sparkle:version (CFBundleVersion)
    public var shortVersion = ""          // sparkle:shortVersionString
    public var channel: String?
    public var minimumSystem: String?
    public var releaseNotesURL: String?
    public var url = ""
    public var length: Int?
    public var edSignature: String?
    public init(shortVersion: String = "", channel: String? = nil) { self.shortVersion = shortVersion; self.channel = channel }
    public var version: AppVersion? { AppVersion(shortVersion.isEmpty ? build : shortVersion) }
}

/// Reads a Sparkle appcast. Unknown elements are ignored; items without a usable version or an https enclosure are dropped.
public enum Appcast {
    public static func parse(_ data: Data) -> [AppcastItem] {
        let d = Delegate(); let p = XMLParser(data: data); p.delegate = d; p.shouldProcessNamespaces = false
        _ = p.parse()
        return d.items.filter { $0.version != nil && $0.url.lowercased().hasPrefix("https://") }
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var items: [AppcastItem] = []
        var cur: AppcastItem?
        var text = ""
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
            text = ""
            if name == "item" { cur = AppcastItem() }
            if name == "enclosure", cur != nil {
                cur?.url = a["url"] ?? ""; cur?.length = a["length"].flatMap(Int.init); cur?.edSignature = a["sparkle:edSignature"]
                if let v = a["sparkle:version"] { cur?.build = v }
                if let v = a["sparkle:shortVersionString"] { cur?.shortVersion = v }
            }
        }
        func parser(_ parser: XMLParser, foundCharacters s: String) { if text.count < 4096 { text += s } }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "title": cur?.title = t
            case "sparkle:version": cur?.build = t
            case "sparkle:shortVersionString": cur?.shortVersion = t
            case "sparkle:channel": cur?.channel = t
            case "sparkle:minimumSystemVersion": cur?.minimumSystem = t
            case "sparkle:releaseNotesLink": cur?.releaseNotesURL = t
            case "item": if let c = cur { items.append(c) }; cur = nil
            default: break
            }
            text = ""
        }
    }
}

// MARK: Policy

public enum UpdateDecision: Sendable, Equatable {
    case update(AppcastItem)
    case upToDate
    /// Every offered version is older than the running one. Never installed, whatever the feed says (SPEC §12, QUALITY.md).
    case downgradeRefused(offered: String)
}

public enum UpdatePolicy {
    /// Picks the newest item the user's channel and macOS allow. A feed that only offers older versions is refused.
    public static func decide(current: AppVersion, items: [AppcastItem], channel: UpdateChannel, system: AppVersion? = nil) -> UpdateDecision {
        let usable = items.filter { i in
            guard channel.accepts(itemChannel: i.channel) else { return false }
            if let m = i.minimumSystem.flatMap(AppVersion.init), let s = system, s < m { return false }
            return i.version != nil
        }
        guard let best = usable.max(by: { $0.version! < $1.version! }) else { return .upToDate }
        let v = best.version!
        if v > current { return .update(best) }
        if v < current { return .downgradeRefused(offered: v.description) }
        return .upToDate
    }

    /// A beta build that follows the stable channel should not be moved to an older stable version; the same check as above covers it.
    /// A stable build is never silently moved onto a pre-release.
    public static func mayInstall(_ item: AppcastItem, over current: AppVersion, channel: UpdateChannel) -> Bool {
        guard let v = item.version, v > current else { return false }
        if v.isPrerelease && channel == .stable { return false }
        return channel.accepts(itemChannel: item.channel)
    }

    public static let checkInterval: TimeInterval = 24 * 3600
    public static func isCheckDue(lastCheck: Date?, now: Date = Date()) -> Bool {
        guard let l = lastCheck else { return true }
        return now.timeIntervalSince(l) >= checkInterval || l > now   // clock moved back: check
    }
}

/// Integrity of a downloaded archive against what the appcast promised. Sparkle verifies the EdDSA signature itself; this is
/// the cheap check that runs first and the one the tampered-archive tests exercise without a key.
public enum ArchiveIntegrity {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case missingSignature, wrongLength(expected: Int, actual: Int), insecureURL
        public var description: String {
            switch self {
            case .missingSignature: "The update has no EdDSA signature."
            case .wrongLength(let e, let a): "The download is \(a) bytes; the feed promised \(e). It was changed or cut short."
            case .insecureURL: "The update is not served over https."
            }
        }
    }
    public static func verify(_ item: AppcastItem, archiveBytes: Int) throws {
        guard item.url.lowercased().hasPrefix("https://") else { throw Failure.insecureURL }
        guard let s = item.edSignature, !s.isEmpty else { throw Failure.missingSignature }
        if let l = item.length, l != archiveBytes { throw Failure.wrongLength(expected: l, actual: archiveBytes) }
    }
}

// MARK: Safe to update now

public struct UpdateActivity: Sendable, Equatable {
    public var operations: [String: OperationInProgress] = [:]   // repo name -> stopped merge, rebase, ...
    public var agentRunActive = false
    public var runningAgents = 0                                   // live agent branches seen by Lens
    public var activeJobs: [String] = []                           // push, pull, clone, ... in flight
    public init(operations: [String: OperationInProgress] = [:], agentRunActive: Bool = false, runningAgents: Int = 0, activeJobs: [String] = []) {
        self.operations = operations; self.agentRunActive = agentRunActive; self.runningAgents = runningAgents; self.activeJobs = activeJobs
    }
}

public enum UpdateSafety: Sendable, Equatable {
    case safe
    case blocked([String])
    public var isSafe: Bool { self == .safe }
    public var reasons: [String] { if case .blocked(let r) = self { r } else { [] } }

    /// Never relaunch in the middle of a merge, rebase, cherry-pick, revert or patch series, an agent run, or a running git job.
    public static func assess(_ a: UpdateActivity) -> UpdateSafety {
        var r: [String] = []
        for (repo, op) in a.operations.sorted(by: { $0.key < $1.key }) { r.append("\(op.title) in progress in \(repo)") }
        if a.agentRunActive { r.append("An agent run is active") }
        else if a.runningAgents > 0 { r.append("\(a.runningAgents) agent\(a.runningAgents == 1 ? " is" : "s are") working") }
        for j in a.activeJobs.sorted() { r.append("\(j) is running") }
        return r.isEmpty ? .safe : .blocked(r)
    }
}

// MARK: Settings

public struct UpdateSettings: Codable, Sendable, Equatable {
    public var checkAutomatically = true
    public var downloadInBackground = true
    public var installWithoutAsking = false
    public var channel: UpdateChannel = .stable
    public init() {}
}

/// Where the feed lives. TODO(release): the host is not decided; set `COMMITTO_FEED_URL` / `SUFeedURL` when it is (see docs/RELEASE.md).
public enum UpdateFeed {
    public static let placeholderHost = "updates.example.invalid"
    public static let defaultURL = "https://\(placeholderHost)/committo/appcast.xml"
    public static func isConfigured(_ url: String) -> Bool { URL(string: url)?.host.map { $0 != placeholderHost && !$0.hasSuffix(".invalid") } ?? false }
}

// MARK: Service seam for MCP and the app

public struct UpdateStatus: Sendable, Equatable {
    public enum State: String, Sendable { case idle, checking, available, downloading, ready, blocked, notConfigured }
    public var state: State
    public var current: String
    public var available: String?
    public var notesURL: String?
    public var reasons: [String] = []
    public init(state: State, current: String, available: String? = nil, notesURL: String? = nil, reasons: [String] = []) {
        self.state = state; self.current = current; self.available = available; self.notesURL = notesURL; self.reasons = reasons
    }
    public var summary: String {
        var s = "Committo \(current): "
        switch state {
        case .idle: s += "up to date."
        case .checking: s += "checking for updates."
        case .available: s += "\(available ?? "a new version") is available" + (notesURL.map { " (notes: \($0))" } ?? "") + "."
        case .downloading: s += "downloading \(available ?? "the update")."
        case .ready: s += "\(available ?? "the update") is downloaded and ready to install."
        case .blocked: s += "update held back: " + reasons.joined(separator: "; ") + "."
        case .notConfigured: s += "no update feed is configured in this build."
        }
        return s
    }
}

public protocol UpdateService: Sendable {
    func check() async -> UpdateStatus
    /// Installs a downloaded update and relaunches, but only when `UpdateSafety` allows it.
    func install() async -> UpdateStatus
}

/// The app registers its Sparkle-backed service here; the CLI has none, so MCP calls from `committo mcp` explain that.
public final class UpdateHub: @unchecked Sendable {
    public static let shared = UpdateHub()
    private let lock = NSLock()
    private var _service: UpdateService?
    public var service: UpdateService? { get { lock.lock(); defer { lock.unlock() }; return _service } set { lock.lock(); _service = newValue; lock.unlock() } }
}

extension Actions {
    static let update: [Action] = [
        Action("update_check", "Check for updates", "Ask the Committo app to check its update feed now. Reports the available version and release notes link; nothing is installed.", tier: .write, repo: false, trace: .spec("SPEC §12")) { _ in
            guard let s = UpdateHub.shared.service else { return "Updates are handled by the Committo app; it is not running in this process." }
            return await s.check().summary
        },
        Action("update_install", "Install update", "Install the downloaded update and relaunch Committo. Refused while a merge or rebase is stopped, an agent run is active or a git job is running.", tier: .write, repo: false, trace: .spec("SPEC §12")) { _ in
            guard let s = UpdateHub.shared.service else { return "Updates are handled by the Committo app; it is not running in this process." }
            return await s.install().summary
        },
    ]
}
