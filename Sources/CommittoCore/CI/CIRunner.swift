import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct Workflow: Identifiable, Hashable, Codable, Sendable {
    public var id: String { "\(file)#\(job)" }
    public let stage: String, job: String, name: String, file: String, events: String
}

public struct CIRunRequest: Codable, Sendable {
    public var repoPath: String          // local runner: working dir
    public var workflowFile: String?
    public var job: String?
    public var event: String = "push"
    public var dryRun = false
    public var secrets: [String: String] = [:]
    /// act `-P` mappings, "runner=image". Nil leaves act's own configuration in charge.
    public var platforms: [String]? = nil
    /// Run containers in the Mac's own architecture instead of emulating amd64. For workflows that don't care.
    public var nativeArchitecture: Bool? = nil
    /// Someone else's code or an unattended run (PR card, agent, LAN runner): nothing may execute outside a container.
    /// Set it through `ActRunner.contained`.
    public var contained: Bool? = nil
    public init(repoPath: String, workflowFile: String? = nil, job: String? = nil, event: String = "push", dryRun: Bool = false) {
        self.repoPath = repoPath; self.workflowFile = workflowFile; self.job = job; self.event = event; self.dryRun = dryRun
    }
}

public enum CIEvent: Sendable { case log(String), finished(success: Bool) }

public protocol CIRunner: Sendable {
    var name: String { get }
    func workflows(in repo: URL) async throws -> [Workflow]
    func run(_ req: CIRunRequest) -> AsyncThrowingStream<CIEvent, Error>
}

/// Local runner: wraps nektos/act (https://github.com/nektos/act). Requires a Docker-compatible runtime.
public struct ActRunner: CIRunner {
    public let name = "Local (act)"
    public init() {}
    public static var isInstalled: Bool { Shell.which("act") != nil }
    public static func userConfigExists() -> Bool {
        let home = NSHomeDirectory()
        return ["\(home)/.actrc", "\(home)/.config/act/actrc", "\(home)/Library/Application Support/act/actrc"]
            .contains { FileManager.default.fileExists(atPath: $0) }
    }

    /// `-P` mappings for these workflow files. Without them act skips macOS jobs (and still exits 0), and without any
    /// config it stops to ask which image to use. `macOnHost` runs macOS jobs directly on this Mac, outside any container,
    /// so only pass it for workflows the user chose to run themselves.
    public static func platforms(workflows: [String], macOnHost: Bool, hasUserConfig: Bool) -> [String] {
        let text = workflows.joined(separator: "\n").split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }.joined(separator: "\n")
        var out: [String] = []
        if !hasUserConfig {
            // ubuntu-latest is always named: one mapping is enough to keep act from asking.
            for l in Set(labels("ubuntu-(latest|[0-9]{2}\\.[0-9]{2})", in: text) + ["ubuntu-latest"]).sorted() {
                let tag = ["ubuntu-22.04", "ubuntu-24.04"].contains(l) ? "act-" + l.dropFirst("ubuntu-".count) : "act-latest"
                out.append("\(l)=catthehacker/ubuntu:\(tag)")
            }
        }
        #if os(macOS)
        if macOnHost { out += macLabels(in: text).map { "\($0)=-self-hosted" } }
        #endif
        return out
    }

    /// The request with `platforms` filled in from the workflow files it will run.
    public static func mapped(_ req: CIRunRequest, macOnHost: Bool, hasUserConfig: Bool = ActRunner.userConfigExists()) -> CIRunRequest {
        var r = req
        let p = platforms(workflows: workflowTexts(req), macOnHost: macOnHost, hasUserConfig: hasUserConfig)
        r.platforms = p.isEmpty ? nil : p
        return r
    }

    /// act only looks at DOCKER_HOST and /var/run/docker.sock, not at the docker CLI's context, so with Colima and the
    /// like it misses a daemon that `docker` reaches. Points it there when the default socket leads nowhere.
    static func dockerOverride(hostSet: Bool, defaultSocket: Bool, contextHost: String?) -> (env: [String: String], args: [String]) {
        guard !hostSet, !defaultSocket, let h = contextHost, h.hasPrefix("unix://") else { return ([:], []) }
        // The socket can't be mounted into the job's container from a VM, so it isn't.
        return (["DOCKER_HOST": h], ["--container-daemon-socket", "-"])
    }

    static func dockerOverride() async -> (env: [String: String], args: [String]) {
        let hostSet = ProcessInfo.processInfo.environment["DOCKER_HOST"]?.isEmpty == false
        let defaultSocket = FileManager.default.fileExists(atPath: "/var/run/docker.sock")   // follows links
        var context: String?
        if !hostSet, !defaultSocket, Shell.which("docker") != nil,
           let r = try? await Shell.run("docker", ["context", "inspect", "--format", "{{.Endpoints.docker.Host}}"], timeout: 15), r.status == 0 {
            context = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return dockerOverride(hostSet: hostSet, defaultSocket: defaultSocket, contextHost: context)
    }

    /// A run the user started to try a workflow on this Mac (the wizard and the CI Runners pane): mapped runners, macOS
    /// jobs on the host, and containers in the Mac's own architecture, since emulated amd64 breaks the setup actions on
    /// some setups.
    public static func forThisMac(_ req: CIRunRequest, hasUserConfig: Bool = ActRunner.userConfigExists()) -> CIRunRequest {
        var r = req
        r.nativeArchitecture = true
        return mapped(r, macOnHost: true, hasUserConfig: hasUserConfig)
    }

    /// The run for code the user didn't choose to execute on this Mac (the PR card, agents, the LAN runner). Containers in
    /// the Mac's own architecture like `forThisMac`, but macOS jobs are never mapped to the host, so they are skipped and
    /// the run fails. Also overrides any `-self-hosted` mapping in the user's act config, which would run on the host.
    public static func contained(_ req: CIRunRequest, hasUserConfig: Bool = ActRunner.userConfigExists(), userConfig: String = ActRunner.userConfigText()) -> CIRunRequest {
        var r = req
        r.contained = true; r.nativeArchitecture = true; r.platforms = nil
        r = mapped(r, macOnHost: false, hasUserConfig: hasUserConfig)
        let text = workflowTexts(r).joined(separator: "\n")
        let hostLabels = userConfig.split(whereSeparator: \.isWhitespace).compactMap { t -> String? in
            guard t.hasSuffix("=-self-hosted") else { return nil }
            var l = t.dropLast("=-self-hosted".count)
            for flag in ["--platform=", "-P=", "-P"] where l.hasPrefix(flag) { l = l.dropFirst(flag.count) }
            return String(l)
        }
        var blocked = Set(macLabels(in: text) + ["macos-latest", "self-hosted"])
        var out = r.platforms ?? []
        for l in hostLabels {
            if l.hasPrefix("ubuntu-") { out.append("\(l)=catthehacker/ubuntu:act-latest") } else { blocked.insert(l) }
        }
        out += blocked.sorted().map { "\($0)=" }   // an empty image makes act skip the job
        r.platforms = out
        return r
    }

    public static func userConfigText() -> String {
        let home = NSHomeDirectory()
        let paths = ["\(home)/.actrc", "\(home)/.config/act/actrc", "\(home)/Library/Application Support/act/actrc"]
            + (ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].map { ["\($0)/act/actrc"] } ?? [])
        return paths.compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }.joined(separator: "\n")
    }

    static func macLabels(in text: String) -> [String] { labels("macos-(latest|[0-9]+)(-(xlarge|large|intel))?", in: text) }

    static func labels(_ pattern: String, in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        return Array(Set(re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } })).sorted()
    }

    static func workflowTexts(_ req: CIRunRequest) -> [String] {
        let dir = URL(fileURLWithPath: req.repoPath).appendingPathComponent(".github/workflows")
        let files = req.workflowFile.map { [$0] } ?? ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasSuffix(".yml") || $0.hasSuffix(".yaml") }
        return files.compactMap { try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
    }

    /// Why an act run that exited 0 is still not a pass: it skipped a job, or ran none at all.
    static func notAPass(skipped: Bool, ran: Bool, dryRun: Bool) -> String? {
        if skipped { return "Not a pass: act skipped a job it can't run here (macOS and Windows runners need a real machine)." }
        if !ran && !dryRun { return "Not a pass: no job ran." }
        return nil
    }

    /// Values that would be read by act as options (and could map a job to the host).
    static func optionLike(_ req: CIRunRequest) -> String? {
        if req.event.isEmpty || req.event.hasPrefix("-") { return "Invalid event name." }
        if req.job?.hasPrefix("-") == true { return "Invalid job id." }
        if let f = req.workflowFile, f.hasPrefix("-") || f.contains("/") { return "Invalid workflow file name." }
        return nil
    }

    public static var dockerRunning: Bool { Shell.which("docker") != nil && FileManager.default.fileExists(atPath: "/var/run/docker.sock") || FileManager.default.fileExists(atPath: NSHomeDirectory() + "/.docker/run/docker.sock") }

    public func workflows(in repo: URL) async throws -> [Workflow] {
        let out = try await Shell.check("act", ["-l"], cwd: repo)
        return Self.parseList(out)
    }
    /// Parses `act -l` table: Stage  Job ID  Job name  Workflow name  Workflow file  Events
    static func parseList(_ out: String) -> [Workflow] {
        let lines = out.split(separator: "\n").map(String.init)
        guard let header = lines.first, header.contains("Job ID") else { return [] }
        func col(_ n: String) -> String.Index? { header.range(of: n)?.lowerBound }
        guard let jobID = col("Job ID"), let jobName = col("Job name"), let wfName = col("Workflow name"), let wfFile = col("Workflow file"), let ev = col("Events") else { return [] }
        let off = { (i: String.Index) in header.distance(from: header.startIndex, to: i) }
        func slice(_ l: String, _ a: Int, _ b: Int?) -> String {
            guard l.count > a else { return "" }
            let s = l.index(l.startIndex, offsetBy: a); let e = b.map { l.index(l.startIndex, offsetBy: min($0, l.count)) } ?? l.endIndex
            return String(l[s..<e]).trimmingCharacters(in: .whitespaces)
        }
        return lines.dropFirst().compactMap { l in
            let job = slice(l, off(jobID), off(jobName)); guard !job.isEmpty else { return nil }
            return Workflow(stage: slice(l, 0, off(jobID)), job: job, name: slice(l, off(wfName), off(wfFile)), file: slice(l, off(wfFile), off(ev)), events: slice(l, off(ev), nil))
        }
    }

    /// The act command line. A contained run names the repository with `-C` so act can be started from an empty directory:
    /// act reads `.actrc` from its working directory, and a PR's own `.actrc` must not add options.
    static func arguments(_ req: CIRunRequest) -> [String] {
        let contained = req.contained == true
        let workflows = (contained ? req.repoPath + "/" : "") + ".github/workflows"
        var args = [req.event]
        if contained { args += ["-C", req.repoPath] }
        if let f = req.workflowFile { args += ["-W", "\(workflows)/\(f)"] } else if contained { args += ["-W", workflows] }
        if let j = req.job { args += ["-j", j] }
        if req.dryRun { args.append("-n") }
        for p in req.platforms ?? [] { args += ["-P", p] }
        // Apple Silicon: act's images are amd64.
        #if arch(arm64)
        args += ["--container-architecture", req.nativeArchitecture == true ? "linux/arm64" : "linux/amd64"]
        #endif
        for (k, _) in req.secrets { args += ["-s", k] }     // value comes from env, never argv
        return args
    }

    public func run(_ req: CIRunRequest) -> AsyncThrowingStream<CIEvent, Error> {
        let argv = Self.arguments(req)
        return AsyncThrowingStream { cont in
            let t = Task {
                if let problem = Self.optionLike(req) { cont.yield(.log(problem)); cont.yield(.finished(success: false)); cont.finish(); return }
                let docker = await Self.dockerOverride()
                var cwd = URL(fileURLWithPath: req.repoPath), scratch: URL?
                if req.contained == true {
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-act-\(UUID().uuidString)")
                    do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false) }
                    catch { cont.finish(throwing: error); return }
                    cwd = dir; scratch = dir
                }
                defer { if let scratch { try? FileManager.default.removeItem(at: scratch) } }
                let tracked = req.dryRun ? nil : await CIRunMonitor.shared.begin(req, runner: "This Mac")
                // Recorded before the stream finishes, because finishing it cancels this task.
                func record(_ passed: Bool) { if let tracked { CIRunMonitor.shared.finish(tracked, Task.isCancelled ? .cancelled : passed ? .success : .failure) } }
                let lines = Shell.stream("act", argv + docker.args, cwd: cwd, env: docker.env.merging(req.secrets) { _, s in s })
                var skipped = false, ran = false
                do {
                    for try await l in lines {
                        if l.contains("Skipping unsupported platform") { skipped = true }
                        if l.contains("Job succeeded") { ran = true }
                        cont.yield(.log(l))
                    }
                    let problem = Self.notAPass(skipped: skipped, ran: ran, dryRun: req.dryRun)
                    if let problem { cont.yield(.log(problem)) }
                    record(problem == nil)
                    cont.yield(.finished(success: problem == nil)); cont.finish()
                } catch { record(false); cont.yield(.finished(success: false)); cont.finish() }
            }
            cont.onTermination = { _ in t.cancel() }
        }
    }
}

/// Runs CI on another machine on your LAN that is running `committo ci-serve`.
public struct RemoteCIRunner: CIRunner {
    public let name: String
    public let baseURL: URL
    public let token: String
    public init(name: String, baseURL: URL, token: String) { self.name = name; self.baseURL = baseURL; self.token = token }

    func request(_ path: String, method: String = "GET", body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: baseURL.appendingPathComponent(path)); r.httpMethod = method
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization"); r.httpBody = body
        r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.timeoutInterval = 3600
        return r
    }
    public func health() async -> Bool { (try? await URLSession.shared.data(for: request("v1/health")))?.1 is HTTPURLResponse }

    public func workflows(in repo: URL) async throws -> [Workflow] {
        guard let remote = await GitRepository(url: repo).remoteURL() else { throw ProviderError(message: "Repo has no origin remote") }
        var c = URLComponents(url: baseURL.appendingPathComponent("v1/workflows"), resolvingAgainstBaseURL: false)!
        c.queryItems = [.init(name: "repo", value: remote)]
        var r = request("v1/workflows"); r.url = c.url
        let (d, _) = try await URLSession.shared.data(for: r)
        return try JSONDecoder().decode([Workflow].self, from: d)
    }
    /// `req.repoPath` is interpreted on the server as a git remote URL; the client sends origin + current ref.
    /// Unpushed work: push a WIP branch first (the UI offers "Push & run").
    public func run(_ req: CIRunRequest) -> AsyncThrowingStream<CIEvent, Error> {
        AsyncThrowingStream { cont in
            let t = Task {
                var tracked: String?
                func record(_ passed: Bool) { if let tracked { CIRunMonitor.shared.finish(tracked, Task.isCancelled ? .cancelled : passed ? .success : .failure) } }
                do {
                    let repo = GitRepository(url: URL(fileURLWithPath: req.repoPath))
                    guard let remote = await repo.remoteURL() else { throw ProviderError(message: "Repo has no origin remote") }
                    let ref = try await repo.currentBranch()
                    var wire = req; wire.repoPath = remote; wire.secrets = [:]
                    let body = try JSONEncoder().encode(RemoteRun(request: wire, ref: ref))
                    var ok = false
                    if !req.dryRun { tracked = await CIRunMonitor.shared.begin(req, runner: name) }
                    func handle(_ line: String) { if line.hasPrefix("::committo-exit::") { ok = line.hasSuffix("0") } else { cont.yield(.log(line)) } }
                    #if canImport(FoundationNetworking)
                    let (data, resp) = try await URLSession.shared.data(for: request("v1/runs", method: "POST", body: body))   // no live streaming on Linux
                    if let h = resp as? HTTPURLResponse, h.statusCode != 200 { throw ProviderError(message: "Runner replied HTTP \(h.statusCode)") }
                    String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).forEach { handle(String($0)) }
                    #else
                    let (bytes, resp) = try await URLSession.shared.bytes(for: request("v1/runs", method: "POST", body: body))
                    if let h = resp as? HTTPURLResponse, h.statusCode != 200 { throw ProviderError(message: "Runner replied HTTP \(h.statusCode)") }
                    for try await line in bytes.lines { handle(line) }
                    #endif
                    record(ok)
                    cont.yield(.finished(success: ok)); cont.finish()
                } catch { record(false); cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in t.cancel() }
        }
    }
}

struct RemoteRun: Codable { var request: CIRunRequest; var ref: String }

public struct CIServerConfig: Codable, Hashable, Identifiable, Sendable {
    public var id: String { url }
    public var name: String
    public var url: String
    public var keychainAccount: String { "ci.\(url)" }
    public init(name: String, url: String) { self.name = name; self.url = url }
    public func runner() -> RemoteCIRunner? { URL(string: url).map { RemoteCIRunner(name: name, baseURL: $0, token: Keychain.get(keychainAccount) ?? "") } }
}
