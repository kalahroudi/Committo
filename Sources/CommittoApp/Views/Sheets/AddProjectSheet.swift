import SwiftUI
import CommittoCore

/// Put any folder (small or huge) under git: scan it, choose what to leave out and what goes to LFS,
/// then stage and make the first commit with live progress. Every step can be cancelled.
struct AddProjectSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let folder: URL

    enum Phase: Equatable { case scanning, review, working, failed(String) }
    @State private var phase: Phase = .scanning
    @State private var scanned = (files: 0, bytes: Int64(0))
    @State private var report: ScanReport?
    @State private var ignore = Set<String>()
    @State private var lfs = Set<String>()
    @State private var optimize = false
    @State private var commit = true
    @State private var message = "Initial commit"
    @State private var step = ""
    @State private var progress: Double?
    @State private var job: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "plus.rectangle.on.folder").font(.title2).foregroundStyle(Theme.gradient)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add \(folder.lastPathComponent) to git").font(.title3.weight(.semibold))
                    Text(folder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            switch phase {
            case .scanning: scanning
            case .review: if let report { review(report) }
            case .working: working
            case .failed(let m): failed(m)
            }
        }
        .padding(22).frame(width: 600)
        .interactiveDismissDisabled(phase == .working)
        .task { await scan() }
        .onDisappear { job?.cancel() }
    }

    // MARK: phases

    var scanning: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Looking through the project…").font(.callout) }
            Text("\(scanned.files.formatted()) files · \(ByteCountFormatter.string(fromByteCount: scanned.bytes, countStyle: .file))")
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Cancel") { job?.cancel(); dismiss() }.keyboardShortcut(.cancelAction) }
        }
    }

    func review(_ r: ScanReport) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 18) {
                stat("\(r.files.formatted())", "files")
                stat(ByteCountFormatter.string(fromByteCount: r.bytes, countStyle: .file), "on disk")
                stat("\(r.largeFileCount)", "over \(r.largeFileThreshold >> 20) MB")
                stat("\(r.elapsedMs) ms", "to scan")
            }
            if !r.suggestedIgnores.isEmpty {
                GroupBox("Leave out (added to .gitignore)") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(r.suggestedIgnores) { s in
                            Toggle(isOn: binding(s.pattern, in: $ignore)) {
                                HStack { Text(s.pattern).font(.system(.callout, design: .monospaced)); Text(s.reason).font(.caption).foregroundStyle(.secondary)
                                    Spacer(); Text("\(s.matches)×").font(.caption).foregroundStyle(.tertiary) }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
            }
            if !r.lfsCandidates.isEmpty {
                GroupBox("Store with Git LFS (large files)") {
                    VStack(alignment: .leading, spacing: 6) {
                        if Shell.which("git-lfs") == nil { Label("git-lfs isn't installed (brew install git-lfs). Without it these files go into history whole.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                        ForEach(r.lfsCandidates.prefix(8)) { c in
                            Toggle(isOn: binding(c.pattern, in: $lfs)) {
                                HStack { Text(c.pattern).font(.system(.callout, design: .monospaced)); Spacer()
                                    Text("\(c.files) file\(c.files == 1 ? "" : "s"), \(ByteCountFormatter.string(fromByteCount: c.bytes, countStyle: .file))").font(.caption).foregroundStyle(.secondary) }
                            }.disabled(Shell.which("git-lfs") == nil)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
            }
            if !r.topDirs.isEmpty {
                DisclosureGroup("Biggest folders") {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(r.topDirs.prefix(8), id: \.path) { d in
                            HStack { Text(d.path).font(.system(.caption, design: .monospaced)); Spacer()
                                Text("\(d.files.formatted()) files · \(ByteCountFormatter.string(fromByteCount: d.bytes, countStyle: .file))").font(.caption).foregroundStyle(.secondary) }
                        }
                    }.padding(.top, 4)
                }.font(.callout)
            }
            Toggle("Optimise git for a large repository (untracked cache, file-system monitor)", isOn: $optimize)
            Toggle("Stage everything and create the first commit", isOn: $commit)
            if commit { TextField("Commit message", text: $message).textFieldStyle(.roundedBorder) }
            HStack {
                if !Engine.isAvailable { Label("Fast engine not found; using plain git (no per-file progress).", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(r.isRepo ? (commit ? "Commit" : "Open") : (commit ? "Create Repository and Commit" : "Create Repository")) { start() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(commit && message.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    var working: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(step).font(.callout.weight(.medium))
            if let progress { ProgressView(value: progress) } else { ProgressView().progressViewStyle(.linear) }
            Text("You can keep using the Mac; this runs at background priority.").font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Cancel") { job?.cancel() }.keyboardShortcut(.cancelAction) }
        }
    }

    func failed(_ m: String) -> some View {
        let e = GitErrorExplainer.explain(message: m)
        return VStack(alignment: .leading, spacing: 10) {
            Label(e.title, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout.weight(.semibold))
            if let s = e.suggestion { Text(s).font(.callout) }
            ScrollView { Text(e.details).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 120)
            HStack { Spacer(); Button("Close", systemImage: "xmark") { dismiss() }; Button("Back", systemImage: "chevron.left") { phase = .review }.buttonStyle(.borderedProminent) }
        }
    }

    func stat(_ v: String, _ l: String) -> some View {
        VStack(alignment: .leading, spacing: 0) { Text(v).font(.title3.weight(.semibold).monospacedDigit()); Text(l).font(.caption).foregroundStyle(.secondary) }
    }
    func binding(_ key: String, in set: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(key) }, set: { if $0 { set.wrappedValue.insert(key) } else { set.wrappedValue.remove(key) } })
    }

    // MARK: work

    func scan() async {
        do {
            for try await e in Engine.scan(folder) {
                switch e {
                case .progress(let f, let b): scanned = (f, b)
                case .done(let r):
                    report = r
                    ignore = Set(r.suggestedIgnores.map(\.pattern))
                    lfs = Shell.which("git-lfs") != nil ? Set(r.lfsCandidates.map(\.pattern)) : []
                    optimize = r.files >= GitRepository.largeRepoFileCount
                    phase = .review
                }
            }
        } catch is CancellationError {} catch { phase = .failed(error.localizedDescription) }
    }

    func start() {
        var plan = ProjectSetupPlan()
        plan.ignore = report?.suggestedIgnores.map(\.pattern).filter(ignore.contains) ?? []
        plan.lfsTrack = report?.lfsCandidates.map(\.pattern).filter(lfs.contains) ?? []
        plan.optimize = optimize
        let msg = message, doCommit = commit, dir = folder
        phase = .working; step = "Setting up the repository…"; progress = nil
        job = Task {
            do {
                let repo = try await GitRepository.prepareProject(at: dir, plan: plan)
                if doCommit {
                    for try await e in Engine.stage(repo) {
                        switch e {
                        case .listing: step = "Finding files to add…"
                        case .started(let t): step = "Adding \(t.formatted()) files"; progress = t > 0 ? 0 : nil
                        case .progress(let d, let t): step = "Adding files: \(d.formatted()) of \(t.formatted())"; progress = Double(d) / Double(max(t, 1))
                        case .done: progress = 1
                        }
                    }
                    try Task.checkCancellation()
                    step = "Writing the first commit…"; progress = nil
                    try await repo.commit(msg)
                }
                model.ops.post(Notice(kind: .success, title: doCommit ? "Created \(dir.lastPathComponent) with its first commit" : "Created repository \(dir.lastPathComponent)"))
                dismiss()
                await model.open(dir)
            } catch is CancellationError {
                model.ops.post(Notice(kind: .info, title: "Stopped. Files staged so far stay staged; nothing was committed."))
                dismiss()
                if GitRepository.isRepository(dir) { await model.open(dir) }
            } catch { phase = .failed(error.localizedDescription) }
        }
    }
}
