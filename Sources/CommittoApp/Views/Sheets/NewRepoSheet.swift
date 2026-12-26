import SwiftUI
import AppKit
import CommittoCore

/// New repository in one screen (SPEC §6, mock 5): name → files → create on the provider → push → branch protection → first CI run.
/// Running it again after a failure resumes where it stopped.
struct NewRepoSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @AppStorage("newRepoParent") private var parentPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Developer").path

    @State private var name = ""
    @State private var description = ""
    @State private var visibility: RepoVisibility = .private
    @State private var owner = ""
    @State private var branch = "main"
    @State private var signCommit = false
    @State private var stack: ProjectStack = .other
    @State private var accountID = "local"
    @State private var license = "none"
    @State private var licenseTouched = false
    @State private var readme = true
    @State private var gitignore = true
    @State private var extras: Set<RepoWizardPlan.Extra> = []
    @State private var lfs = false
    @State private var starterCI = true
    @State private var preset: RulesetPreset? = .team
    @State private var aiReadme = false
    @State private var readmeDraft = ""
    @State private var drafting: Task<Void, Never>?
    @State private var draftError = ""
    @State private var runLocally = true
    @State private var localProblem: String?
    @State private var localState: LocalCI.Outcome?
    @State private var localLog: [String] = []
    @State private var localJob: Task<Void, Never>?
    @State private var created: (folder: URL, stack: ProjectStack, provider: ProviderKind)?

    enum Phase: Equatable { case form, running, done, failed(String) }
    @State private var phase: Phase = .form
    @State private var step: WizardStep?
    @State private var finished: [WizardStep] = []
    @State private var result: WizardResult?
    @State private var ciState = ""
    @State private var job: Task<Void, Never>?

    var account: Account? { model.accounts.first { $0.id == accountID } }
    var folder: URL { URL(fileURLWithPath: parentPath).appendingPathComponent(name) }
    var publish: Bool { account != nil }

    /// The wizard for preview purposes (only the provider kind matters before anything runs).
    var previewProvider: HostingProvider? {
        guard let a = account else { return nil }
        return Providers.make(for: a, token: "preview")
    }
    func currentPlan() -> RepoWizardPlan {
        var p = RepoWizardPlan(folder: folder, name: name)
        p.description = description; p.visibility = visibility; p.owner = owner.isEmpty ? nil : owner; p.defaultBranch = branch
        p.signInitialCommit = signCommit; p.stack = stack; p.license = license == "none" ? nil : license
        p.licenseHolder = owner.isEmpty ? (account?.username ?? NSFullUserName()) : owner
        p.gitignore = gitignore; p.readme = readme; p.extras = extras; p.starterCI = starterCI && publish
        p.readmeText = readme && aiReadme ? readmeDraft : nil
        p.lfsTrack = lfs ? ["*.psd", "*.zip", "*.mp4", "*.mov"] : []
        p.publish = publish; p.ruleset = publish ? preset : nil
        return p
    }
    var problems: [String] {
        var p = RepoWizard(provider: previewProvider).validate(currentPlan())
        if !name.isEmpty, FileManager.default.fileExists(atPath: folder.path), (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == false {
            p.append("The folder \(folder.lastPathComponent) already exists and isn't empty. Use Add Project for existing folders.")
        }
        if lfs && Shell.which("git-lfs") == nil { p.append("git-lfs isn't installed (brew install git-lfs).") }
        return p
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "plus.square.on.square").font(.title2).foregroundStyle(Theme.gradient)
                Text("New repository").font(.title3.weight(.semibold))
            }
            switch phase {
            case .form: form
            case .running: running
            case .done: done
            case .failed(let m): failed(m)
            }
        }
        .padding(22).frame(width: 640)
        .interactiveDismissDisabled(phase == .running)
        .onAppear { if accountID == "local", let a = model.accounts.first(where: { $0.provider.supportsPullRequests }) { accountID = a.id } }
        .onChange(of: visibility) { _, _ in autoLicense() }
        .onChange(of: stack) { _, _ in autoLicense() }
        .task(id: "\(stack.rawValue) \(accountID)") { localProblem = await LocalCI().problem(stack: stack, provider: previewProvider?.kind ?? .github) }
        .onDisappear { job?.cancel(); drafting?.cancel(); localJob?.cancel() }
    }

    func autoLicense() {
        guard !licenseTouched else { return }
        license = LicenseCatalog.suggest(visibility: visibility, stack: stack) ?? "none"
    }

    // MARK: form

    var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                GroupBox("Repository") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
                            TextField("Default branch", text: $branch).textFieldStyle(.roundedBorder).frame(width: 130)
                        }
                        TextField("Description (optional)", text: $description).textFieldStyle(.roundedBorder)
                        HStack {
                            Text("Into").foregroundStyle(.secondary)
                            Text(parentPath.replacingOccurrences(of: NSHomeDirectory(), with: "~")).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Choose…", systemImage: "folder") { choose() }
                        }.font(.callout)
                        HStack {
                            Picker("Language", selection: $stack) { ForEach(ProjectStack.allCases, id: \.self) { Text($0.label).tag($0) } }.frame(width: 240)
                            Toggle("Sign the first commit", isOn: $signCommit)
                        }
                    }.padding(4)
                }
                GroupBox("Where it lives") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Create on", selection: $accountID) {
                            Text("This Mac only").tag("local")
                            ForEach(model.accounts.filter { $0.provider.supportsPullRequests }) { Text("\($0.provider.displayName): \($0.username)").tag($0.id) }
                        }
                        if publish {
                            HStack {
                                Picker("RepoVisibility", selection: $visibility) { ForEach(RepoVisibility.allCases, id: \.self) { Text($0.label).tag($0) } }.pickerStyle(.segmented).frame(width: 260)
                                TextField("Organisation / group (optional)", text: $owner).textFieldStyle(.roundedBorder)
                            }
                        } else if model.accounts.isEmpty {
                            Text("Add a GitHub, GitLab or Bitbucket account in Settings to create it online and set up protection.").font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(4)
                }
                GroupBox("Files") {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("README", isOn: $readme)
                        if readme { readmeOptions.padding(.leading, 20) }
                        Toggle(".gitignore for \(stack.label)", isOn: $gitignore)
                        Picker("License", selection: Binding(get: { license }, set: { license = $0; licenseTouched = true })) {
                            Text("None (all rights reserved)").tag("none")
                            ForEach(LicenseCatalog.all) { Text("\($0.name) (\($0.spdx))\($0.fullText ? "" : ", notice only")").tag($0.spdx) }
                        }
                        if let c = LicenseCatalog.choice(license), !c.fullText {
                            Text("Only a short notice is written for \(c.name). Paste the full text from \(c.url) before publishing.").font(.caption).foregroundStyle(.orange)
                        }
                        Toggle("Starter CI workflow (\(publish ? previewProvider.map { $0.kind.displayName } ?? "" : "needs an account"))", isOn: $starterCI).disabled(!publish)
                        if starterCI && publish {
                            Toggle("Then run it here once with act", isOn: Binding(get: { runLocally && localProblem == nil }, set: { runLocally = $0 }))
                                .disabled(localProblem != nil).padding(.leading, 20)
                            Text(localProblem ?? (LocalCI.runsOnThisMac(stack) ? "The job runs directly on this Mac." : "Runs in Docker; the first time downloads a runner image."))
                                .font(.caption).foregroundStyle(.secondary).padding(.leading, 20)
                        }
                        Picker("Dependency updates", selection: updates) {
                            Text("None").tag(RepoWizardPlan.Extra?.none)
                            Text("Dependabot (GitHub)").tag(RepoWizardPlan.Extra?.some(.dependabot))
                            Text("Renovate").tag(RepoWizardPlan.Extra?.some(.renovate))
                        }.frame(width: 340)
                        if extras.contains(.renovate) { Text("Renovate starts once its app or bot is installed for the repository.").font(.caption).foregroundStyle(.secondary) }
                        if extras.contains(.dependabot) && stack == .other { Text("Pick a language to get a Dependabot config.").font(.caption).foregroundStyle(.secondary) }
                        Toggle("Git LFS for large binaries (*.psd, *.zip, *.mp4, *.mov)", isOn: $lfs)
                        DisclosureGroup("More files") {
                            VStack(alignment: .leading, spacing: 4) {
                                extra(.contributing, "CONTRIBUTING.md"); extra(.security, "SECURITY.md"); extra(.codeowners, "CODEOWNERS")
                                extra(.editorconfig, ".editorconfig"); extra(.prTemplate, "Pull request template")
                            }.padding(.top, 4)
                        }
                    }.padding(4)
                }
                if publish { protection }
                ForEach(problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(publish ? "Create and Push" : "Create") { start() }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(!problems.isEmpty || name.isEmpty || drafting != nil)
                        .help(problems.first ?? "Creates the folder, the files and the first commit" + (publish ? ", the online repository, the push and the protection" : ""))
                }
            }
        }.frame(maxHeight: 560)
    }

    func extra(_ e: RepoWizardPlan.Extra, _ title: String) -> some View {
        Toggle(title, isOn: Binding(get: { extras.contains(e) }, set: { if $0 { extras.insert(e) } else { extras.remove(e) } }))
    }

    var updates: Binding<RepoWizardPlan.Extra?> {
        Binding(get: { extras.contains(.renovate) ? .renovate : extras.contains(.dependabot) ? .dependabot : nil },
                set: { extras.remove(.dependabot); extras.remove(.renovate); if let e = $0 { extras.insert(e) } })
    }

    /// The AI draft: what is sent is shown first, the answer is editable, and without one the template is written.
    @ViewBuilder var readmeOptions: some View {
        Toggle("Draft it with AI", isOn: $aiReadme)
            .disabled(model.agent == nil)
            .help(model.agent == nil ? "No AI agent is available (Settings → Agents)" : "Ask \(model.agent?.displayName ?? "the agent") for a first README")
        if aiReadme, let agent = model.agent {
            let prompt = ReadmeDraft.prompt(for: currentPlan())
            if readmeDraft.isEmpty {
                Text("This will be sent to \(agent.displayName):").font(.caption.weight(.semibold))
                ScrollView { Text(prompt).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 100)
                HStack {
                    if drafting != nil {
                        ProgressView().controlSize(.small)
                        Button("Stop") { drafting?.cancel(); drafting = nil }
                    } else {
                        Button("Send and Draft", systemImage: "sparkles") { draft(agent) }.disabled(name.isEmpty)
                    }
                    Text("Until there is a draft, the template is written.").font(.caption).foregroundStyle(.secondary)
                }
                if !draftError.isEmpty { Text(draftError + " The template will be written.").font(.caption).foregroundStyle(.orange) }
            } else {
                Text("Review and edit; this is written as README.md.").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $readmeDraft).font(.system(size: 11, design: .monospaced)).frame(height: 160).border(.quaternary)
                Button("Discard and Use Template", systemImage: "arrow.uturn.backward") { readmeDraft = ""; aiReadme = false }
            }
        }
    }

    func draft(_ agent: any AgentBackend) {
        let plan = currentPlan()
        draftError = ""
        drafting = Task {
            do {
                let text = try await ReadmeDraft.draft(agent, plan: plan)
                if !Task.isCancelled { readmeDraft = text }
            } catch { if !Task.isCancelled { draftError = "The agent failed: \(error.localizedDescription)" } }
            if !Task.isCancelled { drafting = nil }
        }
    }

    /// What will exist on the provider, per rule, before anything is sent (SPEC §6.3).
    var protection: some View {
        GroupBox("Branch protection on \(branch)") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Preset", selection: $preset) {
                    Text("None").tag(RulesetPreset?.none)
                    ForEach(RulesetPreset.allCases, id: \.self) { Text($0.label).tag(RulesetPreset?.some($0)) }
                }.pickerStyle(.segmented)
                if let preset, let provider = previewProvider {
                    Text(preset.summary).font(.caption).foregroundStyle(.secondary)
                    let spec = RulesetSpec.preset(preset, branch: branch, checks: starterCI ? RepoWizard(provider: provider).checkNames(for: currentPlan()) : [])
                    ForEach(Rulesets.preview(spec, on: provider).lines, id: \.rule) { l in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            switch l.support {
                            case .full: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            case .partial: Image(systemName: "checkmark.circle").foregroundStyle(.orange)
                            case .none: Image(systemName: "minus.circle").foregroundStyle(.secondary)
                            }
                            VStack(alignment: .leading, spacing: 0) {
                                Text(l.rule.title).font(.callout)
                                switch l.support { case .partial(let n), .none(let n): Text(n).font(.caption).foregroundStyle(.secondary); case .full: EmptyView() }
                            }
                        }
                    }
                    Text("Applied after the first push. Rules a provider refuses are listed afterwards; the others still take effect.").font(.caption).foregroundStyle(.tertiary)
                }
            }.padding(4)
        }
    }

    // MARK: phases

    var running: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(WizardStep.allCases, id: \.self) { s in
                if shouldShow(s) {
                    HStack(spacing: 8) {
                        if finished.contains(s) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        else if step == s { ProgressView().controlSize(.small) }
                        else { Image(systemName: "circle").foregroundStyle(.tertiary) }
                        Text(s.label).font(.callout)
                    }
                }
            }
            HStack { Spacer(); Button("Cancel") { job?.cancel() }.keyboardShortcut(.cancelAction) }
        }
    }
    func shouldShow(_ s: WizardStep) -> Bool {
        switch s { case .createRemote, .push: publish; case .protect: publish && preset != nil; default: true }
    }

    var done: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("\(name) is ready", systemImage: "checkmark.seal.fill").foregroundStyle(.green).font(.callout.weight(.semibold))
            if let r = result?.remote, !r.htmlURL.isEmpty, let u = URL(string: r.htmlURL) { Link(r.htmlURL, destination: u).font(.callout) }
            if let rs = result?.rulesets {
                GroupBox("Branch protection") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(rs.outcomes.enumerated()), id: \.offset) { _, o in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                switch o.outcome {
                                case .applied: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                case .skipped: Image(systemName: "minus.circle").foregroundStyle(.secondary)
                                case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                                }
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(o.rule.title).font(.callout)
                                    switch o.outcome { case .skipped(let m), .failed(let m): Text(m).font(.caption).foregroundStyle(.secondary); case .applied: EmptyView() }
                                }
                            }
                        }
                    }.padding(4).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            localResult
            if !ciState.isEmpty { HStack(spacing: 6) { if ciState.hasPrefix("Waiting") { ProgressView().controlSize(.small) }; Text(ciState).font(.callout) } }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent) }
        }
    }

    @ViewBuilder var localResult: some View {
        if let made = created {
            GroupBox("Local CI run (act)") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        if localJob != nil {
                            ProgressView().controlSize(.small); Text("Running…").font(.callout); Spacer()
                            Button("Stop") { localJob?.cancel(); localJob = nil }
                        } else {
                            Text(localState?.summary ?? "Not run.").font(.callout)
                                .foregroundStyle(localState == .failed ? .orange : .primary).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button(localState == nil ? "Run" : "Run Again", systemImage: "play") { runLocal(made) }
                        }
                    }
                    if !localLog.isEmpty {
                        DisclosureGroup("Log") {
                            ScrollView { Text(localLog.joined(separator: "\n")).font(.system(size: 10, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                                .frame(height: 140).defaultScrollAnchor(.bottom)
                        }
                    }
                }.padding(4)
            }
        }
    }

    func runLocal(_ made: (folder: URL, stack: ProjectStack, provider: ProviderKind)) {
        localLog = []; localState = nil
        localJob = Task {
            let (lines, feed) = AsyncStream.makeStream(of: String.self)
            let show = Task { for await l in lines { localLog.append(l); if localLog.count > 300 { localLog.removeFirst() } } }
            defer { feed.finish(); _ = show }
            do {
                let outcome = try await LocalCI().run(folder: made.folder, stack: made.stack, provider: made.provider) { feed.yield($0) }
                if !Task.isCancelled { localState = outcome; localJob = nil }
            } catch {}
        }
    }

    func failed(_ m: String) -> some View {
        let e = GitErrorExplainer.explain(message: m)
        return VStack(alignment: .leading, spacing: 10) {
            Label(e.title, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout.weight(.semibold))
            if let s = e.suggestion { Text(s).font(.callout) }
            if !finished.isEmpty { Text("Already done and kept: " + finished.map(\.label).joined(separator: ", ") + ". Try again to continue from here.").font(.caption).foregroundStyle(.secondary) }
            ScrollView { Text(e.details).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 120)
            HStack {
                Spacer()
                Button("Close", systemImage: "xmark") { dismiss() }
                Button("Edit", systemImage: "chevron.left") { phase = .form }
                Button("Try Again", systemImage: "arrow.clockwise") { start() }.buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: work

    func choose() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.prompt = "Choose"
        if p.runModal() == .OK, let u = p.url { parentPath = u.path }
    }

    func start() {
        let plan = currentPlan(), acct = account, dir = folder
        phase = .running; step = .prepare; finished = []; ciState = ""; created = nil; localState = nil; localLog = []
        let tryLocally = runLocally
        job = Task {
            do {
                var provider: HostingProvider?
                if let acct {
                    guard let token = await AccountStore.shared.resolveToken(for: acct), let p = Providers.make(for: acct, token: token) else {
                        phase = .failed("No saved token for \(acct.provider.displayName). Sign in again in Settings."); return
                    }
                    provider = p
                }
                let wizard = RepoWizard(provider: provider)
                let r = try await wizard.run(plan) { s in Task { @MainActor in
                    if let prev = step, prev != s, !finished.contains(prev) { finished.append(prev) }
                    step = s
                } }
                finished = WizardStep.allCases; step = nil
                result = r; phase = .done
                model.ops.post(Notice(kind: .success, title: "Created \(plan.name)"))
                await model.open(dir)
                if plan.starterCI {
                    let made = (folder: dir, stack: plan.stack, provider: provider?.kind ?? .github)
                    created = made
                    if tryLocally { runLocal(made) }
                }
                if plan.starterCI, let remote = r.remote, let sha = r.headSHA {
                    ciState = "Waiting for the first CI run…"
                    switch try await wizard.waitForFirstCI(repo: remote.fullName, sha: sha) {
                    case .passed: ciState = "First CI run is green."
                    case .failed(let n): ciState = "First CI run failed: \(n.joined(separator: ", ")). Open the CI pane for details."
                    case .timedOut: ciState = "CI is still running. Check the CI pane later."
                    case .noChecks: ciState = "No CI run showed up. Check the provider's Actions or Pipelines page."
                    }
                }
            } catch is CancellationError {
                model.ops.post(Notice(kind: .info, title: "Stopped. What was already created stays; run New Repository again to continue."))
                if phase == .running { dismiss() }
            } catch let e as WizardFailure {
                finished = e.completed; step = nil; phase = .failed(e.message)
            } catch { step = nil; phase = .failed(error.localizedDescription) }
        }
    }
}
