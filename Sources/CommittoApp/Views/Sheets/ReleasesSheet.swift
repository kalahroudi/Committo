import SwiftUI
import CommittoCore

/// Tags and releases (SPEC §7.8): the tag timeline beside a release draft, published in one action.
struct ReleasesSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss

    @State private var timeline: [TagTimelineEntry]?
    @State private var provider: (ReleaseProvider, String)?
    @State private var draft: ReleaseDraft?
    @State private var checks: [ReleaseCheck] = []
    @State private var bump: VersionBump?
    @State private var tag = ""
    @State private var notes = ""
    @State private var isDraft = false
    @State private var prerelease = false
    @State private var polishing = false
    @State private var publishing = false
    @State private var published: PublishedRelease?
    @State private var confirm = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Tags & releases", systemImage: "shippingbox").font(.headline)
                if let provider { Text(provider.1).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("New tag…") { dismiss(); model.tagSheet = TagSheetRequest(mode: .create) }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(12)
            Divider()
            HStack(spacing: 0) {
                timelineList.frame(width: 300)
                Divider()
                ScrollView { draftForm.padding(14) }.frame(maxWidth: .infinity)
            }
        }
        .frame(width: 880, height: 600)
        .task { await load() }
        .task(id: bump) { await prepare() }
        .confirmationDialog("Publish \(tag)?", isPresented: $confirm, titleVisibility: .visible) {
            Button(isDraft ? "Create Draft Release" : "Publish Release", role: .destructive) { publish() }
        } message: {
            Text("This pushes the tag \(tag) and creates a \(isDraft ? "draft " : "")release on \(provider?.0.kind.displayName ?? "the provider"). Others may fetch it at once.")
        }
    }

    var timelineList: some View {
        Group {
            if let timeline, !timeline.isEmpty {
                List(timeline) { t in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Image(systemName: t.isSigned ? "checkmark.seal.fill" : "tag").foregroundStyle(t.isSigned ? .green : .orange)
                                .help(t.isSigned ? "Signed tag" : t.isAnnotated ? "Annotated, unsigned" : "Lightweight, unsigned")
                            Text(t.name).fontWeight(.medium)
                            Spacer()
                            Text(t.date.relative).font(.caption).foregroundStyle(.secondary)
                        }
                        Text("\(t.commitsSincePrevious) commit\(t.commitsSincePrevious == 1 ? "" : "s")\(t.previous.map { " since \($0)" } ?? "")")
                            .font(.caption).foregroundStyle(.secondary)
                        if let r = t.release {
                            HStack(spacing: 6) {
                                Chip(text: r.isDraft ? "Draft release" : "Released", tint: r.isDraft ? .orange : .green)
                                if let d = r.downloads { Text("\(d) download\(d == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary) }
                                if let u = URL(string: r.url) { Link("Open", destination: u).font(.caption) }
                            }
                        }
                    }.padding(.vertical, 2)
                }.listStyle(.inset)
            } else if timeline != nil {
                EmptyState(symbol: "tag", title: "No tags yet", message: "The first release starts at v0.1.0.")
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
    }

    @ViewBuilder var draftForm: some View {
        if let d = draft {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Next release").font(.title3.bold())
                    Spacer()
                    Text(d.previousTag.map { "\(d.changes.count) changes since \($0)" } ?? "First release, \(d.changes.count) changes").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Picker("Version bump", selection: Binding(get: { bump ?? d.bump }, set: { bump = $0 })) {
                        ForEach(VersionBump.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }.pickerStyle(.segmented).fixedSize()
                    TextField("Tag", text: $tag).textFieldStyle(.roundedBorder).frame(width: 140)
                }
                TextEditor(text: $notes).font(.system(size: 12, design: .monospaced)).frame(minHeight: 200)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.15)))
                HStack {
                    Button(polishing ? "Polishing…" : "✦ Polish wording") { polish() }.disabled(polishing || model.agent == nil || notes.isEmpty)
                        .help(model.agent == nil ? "Set up an agent in Settings → Agents" : "The agent rewrites the notes; check them before publishing")
                    Spacer()
                }
                ForEach(checks) { c in
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: c.state == .passed ? "checkmark.circle.fill" : c.state == .failed ? "exclamationmark.triangle.fill" : "questionmark.circle")
                            .foregroundStyle(c.state == .passed ? .green : c.state == .failed ? .orange : .secondary)
                        Text(c.title).fontWeight(.medium)
                        Text(c.detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
                if let p = published {
                    Label("Published \(p.release.tag)\(p.signed ? "" : " (the tag is unsigned: no signing key)")", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    if let u = URL(string: p.release.url) { Link("Open the release", destination: u) }
                } else if let provider {
                    HStack {
                        if provider.0.supportsDraftReleases { Toggle("Draft", isOn: $isDraft) }
                        Toggle("Pre-release", isOn: $prerelease).disabled(!provider.0.supportsDraftReleases)
                        Spacer()
                        if publishing { ProgressView().controlSize(.small) }
                        Button("Publish…") { confirm = true }.buttonStyle(.borderedProminent).tint(Theme.accent)
                            .disabled(publishing || tag.trimmingCharacters(in: .whitespaces).isEmpty || d.changes.isEmpty)
                    }
                } else {
                    Text("Connect a GitHub or GitLab account in Settings → Accounts to publish. Tags can be created without one.").font(.caption).foregroundStyle(.secondary)
                }
            }
        } else { ProgressView("Reading history…").frame(maxWidth: .infinity) }
    }

    func load() async {
        guard let repo = model.current else { return }
        provider = await RemoteContext.releases(repo)
        await loadTimeline()
        await prepare()
    }

    func loadTimeline() async {
        guard let repo = model.current else { return }
        do {
            var entries = try await repo.tagTimeline()
            if let (p, slug) = provider {
                let releases = try await p.releases(repo: slug)
                for i in entries.indices { entries[i].release = releases.first { $0.tag == entries[i].name } }
                timeline = entries
            } else { timeline = entries }
        } catch { timeline = timeline ?? []; model.report(error) }
    }

    func prepare() async {
        guard let repo = model.current else { return }
        do {
            let d = try await repo.releaseDraft(bump: bump, provider: provider)
            guard !Task.isCancelled else { return }
            // A bump change only renames the version; keep edited notes.
            if draft == nil { notes = d.notes }
            draft = d; tag = d.version.description
            checks = await repo.releaseChecks(d, provider: provider)
        } catch is CancellationError {} catch { model.report(error) }
    }

    func polish() {
        guard let repo = model.current, let agent = model.agent else { return }
        polishing = true
        let prompt = "Polish the wording of these release notes. Keep the headings, links, names and every item; invent nothing. Reply with the Markdown only.\n\n\(notes)"
        Task { defer { polishing = false }
            do {
                let text = try await agent.complete(AgentTask(prompt: prompt, workingDirectory: repo.url)).text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { notes = text }
            } catch { model.report(error) }
        }
    }

    func publish() {
        guard let repo = model.current, let (p, slug) = provider, let d = draft else { return }
        let name = tag.trimmingCharacters(in: .whitespaces)
        let release = NewRelease(tag: name, name: name, notes: notes, draft: isDraft, prerelease: prerelease)
        publishing = true
        Task { defer { publishing = false }
            do {
                published = try await repo.publishRelease(release, target: d.target, provider: p, slug: slug)
                await loadTimeline()
                await model.refresh()
            } catch { model.report(error) }
        }
    }
}
