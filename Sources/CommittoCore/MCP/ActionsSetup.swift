import Foundation

/// M5: the last built catalog rows — fork, import, identities, aliases and signing. Git runs some of this configuration
/// later, so the inputs are narrow: saved profiles only, keys already on this Mac only, repository-local config only, and
/// aliases that can't start a shell or name a program.
extension Actions {
    static let setup: [Action] = imports + identities + aliases + signing

    // MARK: Fork and import
    static let imports: [Action] = [
        Action("repo_fork", "Fork a repository", "Fork a repository on a connected GitHub or GitLab account, clone the fork into a folder and add the original as `upstream`.", tier: .write, repo: false,
               params: [.string("source", "owner/repo or the repository URL", required: true, maxLength: 500), .string("parent", "Folder to clone into", required: true, maxLength: 4096),
                        .string("account", "Account id when several are connected", maxLength: 300), .string("owner", "Organisation for the fork (default: you)", maxLength: 200),
                        .string("name", "Name of the fork", maxLength: 200), .boolean("default_branch_only", "Fork only the default branch")],
               trace: .catalog("Fork on the provider, clone it, add `upstream`")) { a in
            guard let parsed = Fork.parseSource(try a.require("source")) else { throw ProviderError(message: "Give the source as owner/repo or its URL.") }
            let accounts = AccountStore.shared.all().filter { ($0.provider == .github || $0.provider == .gitlab) && (parsed.host == nil || $0.host == parsed.host) }
            guard let account = a.string("account").flatMap({ id in accounts.first { $0.id == id } }) ?? (a.string("account") == nil ? accounts.first : nil),
                  let token = await AccountStore.shared.resolveToken(for: account), let provider = Providers.make(for: account, token: token) else {
                throw ProviderError(message: "No matching GitHub or GitLab account. Add one in Committo → Settings → Accounts.")
            }
            let parent = URL(fileURLWithPath: (try a.require("parent") as NSString).expandingTildeInPath)
            let fork = try await Fork.create(on: provider, source: parsed.path,
                                             options: ForkOptions(owner: a.string("owner"), name: a.string("name"), defaultBranchOnly: a.bool("default_branch_only")))
            let folder = fork.fullName.split(separator: "/").last.map(String.init) ?? "fork"
            let dest = parent.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            for try await _ in Clone.run(fork.cloneURL, into: dest, options: CloneOptions()) {}
            let branch = try await GitRepository(url: dest).configureFork(upstreamURL: "https://\(account.host)/\(parsed.path).git")
            return "Forked as \(fork.fullName), cloned into \(dest.path). \(branch) pulls from upstream and pushes to the fork."
        },
        Action("repo_import", "Import a folder", "Turn an existing folder into a repository: git init, .gitignore, optional LFS patterns and large-repo settings, then a first commit unless the secret scan finds a high-severity problem.", tier: .write, repo: false,
               params: [.string("path", "Folder to import", required: true, maxLength: 4096), .strings("ignore", ".gitignore patterns", maxItems: 200),
                        .strings("lfs", "Patterns to store with Git LFS", maxItems: 100), .boolean("large_repo", "Turn on git's large-repository settings"),
                        .string("branch", "Default branch (default main)", maxLength: 200), .string("message", "First commit message (default: Initial commit)", maxLength: 2000),
                        .boolean("no_commit", "Stop before committing")],
               trace: .catalog("Import existing")) { a in
            let dir = URL(fileURLWithPath: (try a.require("path") as NSString).expandingTildeInPath).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory), isDirectory.boolValue else { throw ProviderError(message: "\(dir.path) is not a folder.") }
            guard dir.path != "/", dir.path != URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path else { throw ProviderError(message: "Pick a project folder, not the home or root folder.") }
            if GitRepository.isRepository(dir), await GitRepository(url: dir).hasCommits() { throw ProviderError(message: "\(dir.path) is already a repository with commits.") }
            var plan = ProjectSetupPlan()
            plan.ignore = a.strings("ignore") ?? []; plan.lfsTrack = a.strings("lfs") ?? []; plan.optimize = a.bool("large_repo")
            plan.defaultBranch = try a.optionalRef("branch") ?? "main"
            let repo = try await GitRepository.prepareProject(at: dir, plan: plan)
            RepoStore.shared.touch(dir)
            if a.bool("no_commit") { return "Initialised \(dir.path); nothing committed." }
            let findings = try await SecurityScanner().scanWorkingTree(repo).filter { $0.severity >= .high }
            if !findings.isEmpty { throw ProviderError(message: "Initialised, but not committed — high-severity findings:\n" + findings.map(finding).joined(separator: "\n")) }
            try await repo.stageAll(); try await repo.commit(a.string("message") ?? "Initial commit")
            return "Imported \(dir.path) with its first commit."
        },
    ]

    // MARK: Identity
    static let identities: [Action] = [
        Action("identity_status", "Commit identity", "Who commits in this repository, and the saved identity profiles.", tier: .read,
               trace: .catalog("Identity profiles per repository: name, email, signing; suggested by remote or folder")) { a in
            let id = await (try a.repo()).identity()
            let saved = IdentityProfiles.stored().profiles.map { "  \($0.label): \($0.name) <\($0.email)>" }
            return "\(id.name ?? "(no name)") <\(id.email ?? "no email")>" + (id.hasLocalOverrides ? " (set in this repository)" : " (global)")
                + "\nProfiles:\n" + (saved.isEmpty ? "  none saved" : saved.joined(separator: "\n"))
        },
        Action("identity_apply", "Apply an identity profile", "Write a saved profile's name, email and signing setup into this repository's config.", tier: .write,
               params: [.string("profile", "Label of a saved profile", required: true, maxLength: 200)],
               trace: .catalog("Identity profiles per repository: name, email, signing; suggested by remote or folder")) { a in
            try await applyProfile(try a.require("profile"), from: IdentityProfiles.stored(), to: a.repo())
        },
    ]

    static func applyProfile(_ label: String, from profiles: IdentityProfiles, to repo: GitRepository) async throws -> String {
        guard let p = profiles.profiles.first(where: { $0.label.caseInsensitiveCompare(label) == .orderedSame }) else {
            throw ProviderError(message: "No saved profile is called “\(label.prefix(80))”. Create it in Committo → Settings → Identities.")
        }
        try await repo.apply(p)
        return "Now committing as \(p.name) <\(p.email)> here."
    }

    // MARK: Aliases
    static let aliases: [Action] = [
        Action("alias_list", "List git aliases", "Aliases set in this repository and globally.", tier: .read, trace: .catalog("Config: aliases")) { a in
            let url = try a.repo().url
            let local = await GitAliases.list(scope: .local, in: url).map { "\($0.name) = \($0.command)" }
            let global = await GitAliases.list(scope: .global).map { "\($0.name) = \($0.command) (global)" }
            return Fmt.lines(local + global, empty: "No aliases.")
        },
        Action("alias_set", "Set a git alias", "Add an alias to this repository for a harmless git command (status, log, diff, show, branch, switch, checkout, add, commit, restore). Shell aliases are refused.", tier: .write,
               params: [.string("name", "Alias name", required: true, maxLength: 60), .string("command", "What it runs, e.g. status -sb", required: true, maxLength: 300)],
               trace: .catalog("Config: aliases")) { a in
            let command = try a.require("command")
            if let why = aliasProblem(command) { throw ProviderError(message: why) }
            try await GitAliases.set(try a.require("name"), to: command, scope: .local, in: a.repo().url)
            return "Alias saved."
        },
        Action("alias_remove", "Remove a git alias", "Remove an alias from this repository's config.", tier: .write,
               params: [.string("name", "Alias name", required: true, maxLength: 60)], trace: .catalog("Config: aliases")) { a in
            try await GitAliases.remove(try a.ref("name"), scope: .local, in: a.repo().url); return "Alias removed."
        },
    ]

    /// Why an agent may not store this alias, or nil. The person runs it later, so it must not reach a shell or a program.
    static func aliasProblem(_ command: String) -> String? {
        let safe: Set<String> = ["status", "log", "diff", "show", "branch", "switch", "checkout", "add", "commit", "restore"]
        let words = command.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first, safe.contains(first) else { return "An agent's alias must start with one of: \(safe.sorted().joined(separator: ", "))." }
        if command.contains(where: { "!\"'\\`$;|&<>\n".contains($0) }) { return "Quotes and shell characters aren't allowed." }
        // Long options may be abbreviated, so whole prefixes are refused: --output, --ext-diff, --exec, --textconv.
        if words.contains(where: { w in ["--ou", "--ex", "--te"].contains { w.hasPrefix($0) } }) { return "That option can write files or run programs." }
        return nil
    }

    // MARK: Signing
    static let signing: [Action] = [
        Action("signing_status", "Signing status", "How commits are signed here, any problems, and the SSH and GPG keys on this Mac.", tier: .read,
               trace: .catalog("Signing: SSH, GPG, 1Password")) { a in
            let repo = try a.repo(), id = await repo.identity(), s = id.signing
            let ssh = Signing.sshKeys().map { "  ssh \($0.publicKeyPath.path)" }
            let gpg = await Signing.gpgKeys().filter(\.isUsable).map { "  gpg \($0.fingerprint) \($0.userIDs.first ?? "")" }
            let problems = s.signCommits ? Signing.diagnose(s, email: id.email) : []
            return (s.signCommits ? "Signing with \(s.method.title): \(s.key ?? "no key")" : "Commits are not signed.")
                + (problems.isEmpty ? "" : "\n" + problems.joined(separator: "\n")) + "\nKeys:\n" + Fmt.lines(ssh + gpg, empty: "  none found")
        },
        Action("signing_set", "Set up commit signing", "Sign this repository's commits with an SSH or GPG key that is already on this Mac, or turn signing off here.", tier: .write,
               params: [.string("method", "What to use", required: true, choices: ["ssh", "gpg", "off"]), .string("key", "Public key path (ssh) or fingerprint (gpg), as listed by signing_status", maxLength: 4096),
                        .boolean("sign_tags", "Also sign tags")], trace: .catalog("Signing: SSH, GPG, 1Password")) { a in
            let repo = try a.repo()
            switch a.string("method") {
            case "ssh":
                let path = (try a.require("key") as NSString).expandingTildeInPath
                guard let key = Signing.sshKeys().first(where: { $0.publicKeyPath.path == path }) else { throw ProviderError(message: "That is not a key in ~/.ssh.") }
                guard let email = await repo.identity().email else { throw ProviderError(message: "Set an email for this repository first.") }
                try await Signing.configureSSH(key: key, email: email, scope: .local(repo), signTags: a.bool("sign_tags"))
            case "gpg":
                let fingerprint = try a.require("key")
                guard await Signing.gpgKeys().contains(where: { $0.fingerprint == fingerprint && $0.isUsable }) else { throw ProviderError(message: "No usable GPG key with that fingerprint.") }
                try await Signing.configureGPG(fingerprint: fingerprint, scope: .local(repo), signTags: a.bool("sign_tags"))
            default:
                try await Signing.disable(scope: .local(repo))
                return "Signing is off for this repository."
            }
            return "Commits here are now signed."
        },
    ]
}
