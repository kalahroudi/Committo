import SwiftUI
import AppKit
import CommittoCore

/// Clone from a URL into a chosen folder. Runs in the background with progress in the activity bar.
struct CloneSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @AppStorage("cloneParent") private var parentPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Developer").path
    @State private var url = ""
    @State private var branch = ""
    @State private var shallow = false
    @State private var submodules = true
    @State private var sshToHTTPS = false
    @State private var lfs = 0
    @FocusState private var focused: Bool

    var name: String { url.split(separator: "/").last.map { String($0).replacingOccurrences(of: ".git", with: "") } ?? "" }
    var destination: URL { URL(fileURLWithPath: parentPath).appendingPathComponent(name) }
    var exists: Bool { !name.isEmpty && FileManager.default.fileExists(atPath: destination.path) }
    var valid: Bool { url.contains("/") || url.contains(":") }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Clone repository").font(.title3.weight(.semibold))
            TextField("https://github.com/owner/repo.git or git@github.com:owner/repo.git", text: $url)
                .textFieldStyle(.roundedBorder).focused($focused)
            HStack {
                Text("Into").foregroundStyle(.secondary)
                Text(destination.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Choose…", systemImage: "folder") { choose() }
            }.font(.callout)
            if exists { Label("A folder with that name already exists there.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
            DisclosureGroup("Options") {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Branch (default branch if empty)", text: $branch).textFieldStyle(.roundedBorder)
                    Toggle("Shallow clone (latest commit only; much faster for big histories)", isOn: $shallow)
                    Toggle("Initialise submodules", isOn: $submodules)
                    Toggle("Use HTTPS for SSH submodule URLs", isOn: $sshToHTTPS).disabled(!submodules)
                    Picker("Git LFS files", selection: $lfs) { Text("Download now").tag(0); Text("On demand").tag(1) }.pickerStyle(.segmented)
                }.padding(.top, 6)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Clone") { start() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(!valid || exists)
            }
        }
        .padding(22).frame(width: 520)
        .onAppear {
            focused = true
            if let s = NSPasteboard.general.string(forType: .string), s.hasPrefix("https://") || s.hasPrefix("git@"), s.count < 300 { url = s.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
    }

    func choose() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.prompt = "Choose"
        if p.runModal() == .OK, let u = p.url { parentPath = u.path }
    }

    func start() {
        let parent = URL(fileURLWithPath: parentPath)
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var o = CloneOptions()
        o.branch = branch.isEmpty ? nil : branch
        o.depth = shallow ? 1 : nil
        o.submodules = submodules; o.sshToHTTPS = sshToHTTPS
        o.lfs = lfs == 0 ? .now : .onDemand
        model.clone(url.trimmingCharacters(in: .whitespacesAndNewlines), to: parent, options: o)
        dismiss()
    }
}

/// A one-field sheet for naming things (branch, tag, stash) instead of inventing names.
struct NamePrompt: View {
    @Environment(\.dismiss) var dismiss
    let title: String
    let placeholder: String
    var message: String? = nil
    var action: String = "Create"
    var initial: String = ""
    let onSubmit: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The rules of `git check-ref-format`, enough to catch typos before git does.
    var problem: String? {
        if trimmed.isEmpty { return nil }
        if trimmed.contains(" ") { return "No spaces (use - or /)" }
        if trimmed.contains("..") || trimmed.hasSuffix(".lock") || trimmed.hasSuffix("/") || trimmed.hasPrefix("-")
            || trimmed.contains(where: { "~^:?*[\\".contains($0) }) { return "Not a valid git name" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            if let message { Text(message).font(.callout).foregroundStyle(.secondary) }
            TextField(placeholder, text: $text).textFieldStyle(.roundedBorder).focused($focused).onSubmit(submit)
            if let p = problem { Text(p).font(.caption).foregroundStyle(.orange) }
            HStack { Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action, action: submit).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(trimmed.isEmpty || problem != nil)
            }
        }.padding(20).frame(width: 380).onAppear { text = initial; focused = true }
    }
    func submit() { guard !trimmed.isEmpty, problem == nil else { return }; dismiss(); onSubmit(trimmed) }
}
