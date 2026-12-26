import Foundation

// MARK: Local run of the generated CI (SPEC §6.6)

/// Runs the wizard's starter workflow once with `act`, so the first pull request isn't the first test.
public struct LocalCI: Sendable {
    public enum Outcome: Equatable, Sendable {
        case passed
        case failed
        /// Nothing ran; the reason says what is missing.
        case unavailable(String)

        public var summary: String {
            switch self {
            case .passed: "Local CI run passed (act)."
            case .failed: "Local CI run failed (act). The log says why."
            case .unavailable(let why): why
            }
        }
    }

    /// Seams so tests run without act or Docker.
    public struct Deps: Sendable {
        public var runner: any CIRunner
        public var actInstalled: @Sendable () -> Bool
        /// Whether a Docker daemon answers.
        public var dockerReady: @Sendable () async -> Bool
        /// True when the user has an actrc, which then decides the runner images.
        public var hasActConfig: @Sendable () -> Bool
        public init(runner: any CIRunner = ActRunner(),
                    actInstalled: @escaping @Sendable () -> Bool = { ActRunner.isInstalled },
                    dockerReady: @escaping @Sendable () async -> Bool = { await LocalCI.dockerAnswers() },
                    hasActConfig: @escaping @Sendable () -> Bool = { LocalCI.userActConfigExists() }) {
            self.runner = runner; self.actInstalled = actInstalled; self.dockerReady = dockerReady; self.hasActConfig = hasActConfig
        }
    }

    public let deps: Deps
    public init(deps: Deps = Deps()) { self.deps = deps }

    public static func dockerAnswers() async -> Bool {
        guard Shell.which("docker") != nil else { return false }
        return (try? await Shell.run("docker", ["info", "--format", "{{.ServerVersion}}"], timeout: 15))?.status == 0
    }

    public static func userActConfigExists() -> Bool {
        let home = NSHomeDirectory()
        return ["\(home)/.actrc", "\(home)/.config/act/actrc", "\(home)/Library/Application Support/act/actrc"]
            .contains { FileManager.default.fileExists(atPath: $0) }
    }

    /// The Swift workflow uses a macOS runner; act can only run that directly on a Mac, without a container.
    public static func runsOnThisMac(_ stack: ProjectStack) -> Bool {
        #if os(macOS)
        stack == .swift
        #else
        false
        #endif
    }

    /// Why the starter CI can't run here, or nil when it can.
    public func problem(stack: ProjectStack, provider: ProviderKind) async -> String? {
        if provider != .github { return "act runs GitHub Actions workflows only, so the \(provider.displayName) pipeline can't be tried locally." }
        if !deps.actInstalled() { return "act isn't installed (brew install act), so the CI was not run locally." }
        if stack == .swift && !Self.runsOnThisMac(stack) { return "The Swift workflow needs a macOS runner, which act only has on a Mac." }
        if !Self.runsOnThisMac(stack), await !deps.dockerReady() { return "Docker isn't running (or isn't installed), so act can't run the CI. Start it and try again." }
        return nil
    }

    func request(folder: URL, stack: ProjectStack) -> CIRunRequest {
        var r = CIRunRequest(repoPath: folder.path, workflowFile: "ci.yml", job: "build")
        // Without a mapping act skips macOS jobs (and still exits 0); without any config it stops to ask which image to use.
        if Self.runsOnThisMac(stack) { r.platforms = ["macos-15=-self-hosted"] }
        else if !deps.hasActConfig() { r.platforms = ["ubuntu-latest=catthehacker/ubuntu:act-latest"] }
        return r
    }

    /// Runs `.github/workflows/ci.yml` in `folder`. Every output line goes to `onLine`. Cancelling kills act.
    public func run(folder: URL, stack: ProjectStack, provider: ProviderKind = .github, onLine: @Sendable (String) -> Void = { _ in }) async throws -> Outcome {
        if let why = await problem(stack: stack, provider: provider) { return .unavailable(why) }
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(".github/workflows/ci.yml").path) else {
            return .unavailable("There is no .github/workflows/ci.yml to run.")
        }
        var ok = false, skipped = false
        for try await e in deps.runner.run(request(folder: folder, stack: stack)) {
            switch e {
            case .log(let l):
                if l.contains("Skipping unsupported platform") { skipped = true }
                onLine(l)
            case .finished(let s): ok = s
            }
        }
        try Task.checkCancellation()
        if skipped { return .unavailable("act skipped the job (no runner for its platform), so nothing was tested.") }
        return ok ? .passed : .failed
    }
}

// MARK: AI-drafted README (SPEC §6.4)

/// Asks the configured agent for a README from the wizard's own fields. Nothing from disk is sent.
public enum ReadmeDraft {
    /// Exactly what goes to the agent; the wizard shows this before sending.
    public static func prompt(for plan: RepoWizardPlan) -> String {
        let description = plan.description.trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        Write a README.md for a new software project.
        Name: \(plan.name)
        Description: \(description.isEmpty ? "(none given)" : description)
        Language: \(plan.stack.label)
        License: \(plan.license.map { LicenseCatalog.choice($0)?.name ?? $0 } ?? "none")

        The project has no code yet. Do not invent features, commands, badges or links; leave a short TODO line where something isn't known.
        Keep it under 60 lines. Do not read or change any files. Reply with the Markdown only.
        """
    }

    /// Drops a code fence the agent may have wrapped the whole answer in.
    static func clean(_ text: String) -> String {
        var lines = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        if lines.count >= 2, lines[0].hasPrefix("```"), lines[lines.count - 1] == "```" { lines = Array(lines.dropFirst().dropLast()) }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Runs the agent in an empty temporary folder, so it has nothing to read. Throws when it answers nothing.
    public static func draft(_ agent: any AgentBackend, plan: RepoWizardPlan) async throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-readme-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let text = clean(try await agent.complete(AgentTask(prompt: prompt(for: plan), workingDirectory: dir, maxTurns: 3)).text)
        try Task.checkCancellation()
        if text.isEmpty { throw ProviderError(message: "\(agent.displayName) returned an empty README.") }
        return text
    }
}
