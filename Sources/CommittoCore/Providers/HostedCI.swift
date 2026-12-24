import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One state for GitHub Actions and GitLab CI runs, jobs and steps (SPEC §7.9).
public enum CIState: String, Codable, Sendable {
    case queued, running, success, failure, cancelled, skipped
    public var isActive: Bool { self == .queued || self == .running }

    static func github(status: String?, conclusion: String?) -> CIState {
        switch status {
        case "completed":
            switch conclusion {
            case "success", "neutral": .success
            case "cancelled": .cancelled
            case "skipped": .skipped
            default: .failure
            }
        case "in_progress": .running
        default: .queued
        }
    }
    static func gitlab(_ status: String?) -> CIState {
        switch status {
        case "success": .success
        case "failed": .failure
        case "canceled": .cancelled
        case "skipped", "manual": .skipped
        case "running", "canceling": .running
        default: .queued
        }
    }
}

public struct HostedRun: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String, title: String, ref: String, sha: String
    public let state: CIState
    public let url: String
    public let updatedAt: Date
}
public struct HostedStep: Hashable, Sendable { public let name: String; public let state: CIState }
public struct HostedJob: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let state: CIState
    public let runner: String?
    public let steps: [HostedStep]
}

/// The hosted CI of a provider that has one.
public protocol HostedCI: Sendable {
    var ciName: String { get }
    /// GitHub serves a job's log only after the job ends; GitLab serves a running job's trace.
    var hasLiveLog: Bool { get }
    func runs(repo: String, branch: String?, limit: Int) async throws -> [HostedRun]
    func jobs(repo: String, runID: String) async throws -> [HostedJob]
    func jobLog(repo: String, jobID: String) async throws -> String
    func rerun(repo: String, runID: String, failedOnly: Bool) async throws
    func cancel(repo: String, runID: String) async throws
}

public enum CILog {
    /// The last `lines` lines without terminal escape codes; GitLab section markers are dropped.
    public static func tail(_ raw: String, lines: Int = 200) -> [String] {
        let tail = raw.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines + 1).map { String($0) }
        var out = tail.map { line in
            line.replacingOccurrences(of: "section_(start|end):[0-9]+:[A-Za-z0-9_\\[\\]=,.-]*\r?", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\r", with: "")
        }
        if out.last == "" { out.removeLast() }
        return Array(out.suffix(lines).map { String($0.prefix(4_000)) })
    }
}

/// How long to wait before the next poll of a hosted run: short while things change,
/// doubling while they don't, so a quiet or failing run costs few requests.
public struct PollBackoff: Sendable {
    public let base: Int, maximum: Int
    public private(set) var seconds: Int
    public init(base: Int = 5, maximum: Int = 60) { self.base = base; self.maximum = maximum; seconds = base }
    public mutating func next(changed: Bool) -> Int {
        seconds = changed ? base : min(seconds * 2, maximum)
        return seconds
    }
}

extension GitHubProvider: HostedCI {
    public var ciName: String { "GitHub Actions" }
    public var hasLiveLog: Bool { false }

    static func segment(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }

    func run(_ j: JSONValue) -> HostedRun {
        HostedRun(id: j["id"]?.int.map(String.init) ?? "", name: j["name"]?.string ?? "", title: j["display_title"]?.string ?? "",
                  ref: j["head_branch"]?.string ?? "", sha: j["head_sha"]?.string ?? "",
                  state: .github(status: j["status"]?.string, conclusion: j["conclusion"]?.string),
                  url: j["html_url"]?.string ?? "", updatedAt: HTTP.date(j["updated_at"]?.string))
    }
    public func runs(repo: String, branch: String?, limit: Int) async throws -> [HostedRun] {
        let filter = branch.map { "&branch=\(Self.segment($0))" } ?? ""
        return try await HTTP.json(request("/repos/\(repo)/actions/runs?per_page=\(limit)\(filter)"))["workflow_runs"]?.array?.map(run) ?? []
    }
    public func jobs(repo: String, runID: String) async throws -> [HostedJob] {
        try await HTTP.json(request("/repos/\(repo)/actions/runs/\(Self.segment(runID))/jobs?filter=latest&per_page=100"))["jobs"]?.array?.map { j in
            HostedJob(id: j["id"]?.int.map(String.init) ?? "", name: j["name"]?.string ?? "",
                      state: .github(status: j["status"]?.string, conclusion: j["conclusion"]?.string), runner: j["runner_name"]?.string,
                      steps: j["steps"]?.array?.map { HostedStep(name: $0["name"]?.string ?? "", state: .github(status: $0["status"]?.string, conclusion: $0["conclusion"]?.string)) } ?? [])
        } ?? []
    }
    public func jobLog(repo: String, jobID: String) async throws -> String {
        String(decoding: try await HTTP.data(request("/repos/\(repo)/actions/jobs/\(Self.segment(jobID))/logs")), as: UTF8.self)
    }
    public func rerun(repo: String, runID: String, failedOnly: Bool) async throws {
        _ = try await HTTP.data(request("/repos/\(repo)/actions/runs/\(Self.segment(runID))/\(failedOnly ? "rerun-failed-jobs" : "rerun")", method: "POST"))
    }
    public func cancel(repo: String, runID: String) async throws {
        _ = try await HTTP.data(request("/repos/\(repo)/actions/runs/\(Self.segment(runID))/cancel", method: "POST"))
    }
}

extension GitLabProvider: HostedCI {
    public var ciName: String { "GitLab CI" }
    public var hasLiveLog: Bool { true }

    func id(_ s: String) throws -> Int {
        guard let n = Int(s), n > 0 else { throw ProviderError(message: "GitLab pipeline and job ids are numbers.") }
        return n
    }
    public func runs(repo: String, branch: String?, limit: Int) async throws -> [HostedRun] {
        let filter = branch.map { "&ref=\(enc($0))" } ?? ""
        return try await HTTP.json(request("/projects/\(enc(repo))/pipelines?per_page=\(limit)\(filter)")).array?.map { j in
            let n = j["id"]?.int ?? 0
            return HostedRun(id: String(n), name: j["name"]?.string ?? "Pipeline #\(n)", title: j["source"]?.string ?? "", ref: j["ref"]?.string ?? "",
                             sha: j["sha"]?.string ?? "", state: .gitlab(j["status"]?.string), url: j["web_url"]?.string ?? "", updatedAt: HTTP.date(j["updated_at"]?.string))
        } ?? []
    }
    public func jobs(repo: String, runID: String) async throws -> [HostedJob] {
        let list = try await HTTP.json(request("/projects/\(enc(repo))/pipelines/\(try id(runID))/jobs?per_page=100")).array ?? []
        // The API lists newest first; stages read in creation order.
        return list.sorted { ($0["id"]?.int ?? 0) < ($1["id"]?.int ?? 0) }.map { j in
            HostedJob(id: j["id"]?.int.map(String.init) ?? "", name: [j["stage"]?.string, j["name"]?.string].compactMap { $0 }.joined(separator: " / "),
                      state: .gitlab(j["status"]?.string), runner: j["runner"]?["description"]?.string, steps: [])
        }
    }
    public func jobLog(repo: String, jobID: String) async throws -> String {
        String(decoding: try await HTTP.data(request("/projects/\(enc(repo))/jobs/\(try id(jobID))/trace")), as: UTF8.self)
    }
    /// GitLab's retry only restarts failed and cancelled jobs, whatever `failedOnly` says.
    public func rerun(repo: String, runID: String, failedOnly: Bool) async throws {
        _ = try await HTTP.data(request("/projects/\(enc(repo))/pipelines/\(try id(runID))/retry", method: "POST"))
    }
    public func cancel(repo: String, runID: String) async throws {
        _ = try await HTTP.data(request("/projects/\(enc(repo))/pipelines/\(try id(runID))/cancel", method: "POST"))
    }
}
