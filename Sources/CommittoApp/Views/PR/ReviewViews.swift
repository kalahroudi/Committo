import SwiftUI
import CommittoCore

/// Approve / request changes / comment, limited to what the provider offers.
struct ReviewVerdictCard: View {
    @Environment(AppModel.self) var model
    let pr: PullRequest, provider: HostingProvider
    @State private var message = ""
    @State private var sent: ReviewVerdict?

    var offered: [ReviewVerdict] { ReviewVerdict.allCases.filter { $0.isSupported(by: provider.capabilities) } }

    var body: some View {
        if !offered.isEmpty {
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Your review", systemImage: "checkmark.bubble").font(.headline)
                    TextEditor(text: $message).frame(height: 60).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.15)))
                    HStack {
                        if let sent { Label("\(sent.label) sent", systemImage: "checkmark").foregroundStyle(.green).font(.caption) }
                        Spacer()
                        ForEach(offered, id: \.self) { v in
                            BusyButton(title: v.label, symbol: v.symbol, prominent: v == .approve, disabledReason: reason(v)) { await submit(v) }
                        }
                    }
                }
            }
        }
    }

    func reason(_ v: ReviewVerdict) -> String? {
        let empty = message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if pr.state != "open" { return "This pull request is \(pr.state)" }
        if v != .approve && empty { return v == .comment ? "Write a comment first" : "Say what should change" }
        return nil
    }
    func submit(_ v: ReviewVerdict) async {
        do { try await provider.submitReview(repo: pr.repo, number: pr.number, verdict: v, body: message); sent = v; message = "" } catch { model.report(error) }
    }
}

/// The changed files with their patches. Click a line's bubble to comment on it (when the provider supports it); existing comments show under their line.
struct PRFilesReview: View {
    @Environment(AppModel.self) var model
    let pr: PullRequest, provider: HostingProvider, files: [PRFile]
    @State private var comments: [ReviewComment] = []
    @State private var open: Set<String> = []

    var canComment: Bool { provider.capabilities.contains(.inlineComments) && pr.state == "open" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text("Files · \(files.count)").font(.headline); Spacer()
                if !comments.isEmpty { Chip(text: "\(comments.count) inline comment\(comments.count == 1 ? "" : "s")", symbol: "text.bubble") } }
            ForEach(files) { f in
                let fileComments = comments.filter { $0.path == f.filename }
                DisclosureGroup(isExpanded: Binding(get: { open.contains(f.id) }, set: { if $0 { open.insert(f.id) } else { open.remove(f.id) } })) {
                    if let patch = f.patch {
                        FilePatchView(pr: pr, provider: provider, file: f, lines: PatchLines.parse(patch), comments: fileComments, canComment: canComment) { await reload() }
                    } else { Text("No patch available (binary or too large). Review it locally.").font(.caption).foregroundStyle(.secondary) }
                } label: {
                    HStack { Text(f.filename).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                        if !fileComments.isEmpty { Label("\(fileComments.count)", systemImage: "text.bubble").font(.caption).foregroundStyle(Theme.accent2) }
                        Spacer(); ChurnBar(adds: f.additions, dels: f.deletions) }.frame(minHeight: 26).contentShape(Rectangle())
                }
            }
        }
        .task { await reload() }
    }
    func reload() async { comments = (try? await provider.reviewComments(repo: pr.repo, number: pr.number)) ?? comments }
}

struct FilePatchView: View {
    @Environment(AppModel.self) var model
    let pr: PullRequest, provider: HostingProvider, file: PRFile, lines: [PatchLine], comments: [ReviewComment], canComment: Bool
    let onPosted: () async -> Void
    @State private var composing: Int?
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines) { l in
                HStack(spacing: 0) {
                    Text(l.oldLine.map(String.init) ?? "").frame(width: 38, alignment: .trailing).foregroundStyle(.tertiary)
                    Text(l.newLine.map(String.init) ?? "").frame(width: 38, alignment: .trailing).foregroundStyle(.tertiary)
                    Group {
                        if canComment && l.isCommentable {
                            Button { composing = composing == l.id ? nil : l.id; text = "" } label: { Image(systemName: "plus.bubble").font(.system(size: 10)) }
                                .buttonStyle(.plain).frame(width: 24, height: 18).help("Comment on line \(l.newLine ?? 0)")
                        } else { Color.clear }
                    }.frame(width: 24)
                    Text(l.kind == .hunk ? l.text : (l.kind == .added ? "+" : l.kind == .removed ? "-" : " ") + l.text)
                        .frame(maxWidth: .infinity, alignment: .leading).lineLimit(1)
                }
                .font(.system(size: 11, design: .monospaced))
                .background(l.kind == .added ? Color.green.opacity(0.12) : l.kind == .removed ? Color.red.opacity(0.12) : l.kind == .hunk ? Color.blue.opacity(0.08) : .clear)
                ForEach(comments.filter { $0.line != nil && $0.line == l.newLine && l.kind != .removed }) { c in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("@\(c.author) · \(c.createdAt.relative)").font(.caption2).foregroundStyle(.secondary)
                        Text(c.body).font(.caption).textSelection(.enabled)
                    }.padding(8).frame(maxWidth: .infinity, alignment: .leading).background(Theme.accent2.opacity(0.1), in: RoundedRectangle(cornerRadius: 6)).padding(.leading, 100).padding(.vertical, 2)
                }
                if composing == l.id, let line = l.newLine {
                    VStack(alignment: .trailing, spacing: 4) {
                        TextEditor(text: $text).frame(height: 56).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.2)))
                        HStack { Button("Cancel") { composing = nil }
                            BusyButton(title: "Comment", symbol: "text.bubble", prominent: true, disabledReason: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Write something first" : nil) { await post(line) } }
                    }.padding(.leading, 100).padding(.vertical, 4)
                }
            }
        }
        .textSelection(.enabled)
    }

    func post(_ line: Int) async {
        do { try await provider.addReviewComment(repo: pr.repo, number: pr.number, path: file.filename, line: line, body: text, commitSHA: pr.headSHA); composing = nil; text = ""; await onPosted() }
        catch { model.report(error) }
    }
}

/// Adds "Closes #n" to the pull request description for an open issue.
struct LinkIssueButton: View {
    @Environment(AppModel.self) var model
    let pr: PullRequest, provider: HostingProvider
    @State private var show = false
    @State private var issues: [Issue] = []
    @State private var loading = false
    @State private var linked: Int?

    var body: some View {
        Button { show = true } label: { Label(linked.map { "Linked #\($0)" } ?? "Link issue", systemImage: "link") }
            .help("Add “Closes #n” to the pull request description")
            .popover(isPresented: $show) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Link an issue").font(.headline)
                    if loading { ProgressView().controlSize(.small) }
                    else if issues.isEmpty { Text("No open issues.").foregroundStyle(.secondary) }
                    ScrollView { VStack(alignment: .leading, spacing: 2) {
                        ForEach(issues) { i in
                            let done = IssueWork.isLinked(body: pr.body, issue: i.number) || linked == i.number
                            Button { Task { await link(i) } } label: {
                                HStack { Text("#\(i.number)").foregroundStyle(.secondary); Text(i.title).lineLimit(1); Spacer(); if done { Image(systemName: "checkmark").foregroundStyle(.green) } }
                                    .frame(minHeight: 26).contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(done).help(done ? "Already linked" : "Closes #\(i.number) when this merges")
                        }
                    } }.frame(maxHeight: 240)
                }.padding(12).frame(width: 340)
                .task { loading = true; issues = (try? await provider.issues(repo: pr.repo, filter: IssueFilter())) ?? []; loading = false }
            }
    }
    func link(_ i: Issue) async {
        do { try await provider.updatePullRequestBody(repo: pr.repo, number: pr.number, body: IssueWork.linking(body: pr.body, issue: i.number)); linked = i.number; show = false }
        catch { model.report(error) }
    }
}
