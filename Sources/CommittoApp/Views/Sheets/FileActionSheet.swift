import SwiftUI
import CommittoCore

/// Rename / move (`git mv`, asks for the new path) or delete (`git rm`, confirms and says how to undo) one tracked file.
struct FileActionSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let target: FileActionTarget
    @State private var text = ""
    @FocusState private var focused: Bool

    var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var problem: String? {
        if trimmed.isEmpty || trimmed == target.path { return nil }
        if trimmed.hasPrefix("/") { return "Use a path inside the repository, like docs/name.txt" }
        let parts = trimmed.split(separator: "/")
        if parts.contains("..") || parts.contains(".") || parts.first == ".git" { return "Not a path inside the repository" }
        if trimmed.hasSuffix("/") { return "End with a file name" }
        if let r = model.current, FileManager.default.fileExists(atPath: r.url.appendingPathComponent(trimmed).path),
           trimmed.lowercased() != target.path.lowercased() { return "\(trimmed) already exists" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch target {
            case .move(let path):
                Label("Rename or move", systemImage: "pencil.and.list.clipboard").font(.headline)
                Text("New path for \(path). Folders that don't exist yet are created; uncommitted edits move with the file.").font(.callout).foregroundStyle(.secondary)
                TextField("folder/name.ext", text: $text).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                    .focused($focused).onSubmit(submit)
                if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
                HStack { Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Move") { submit() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .disabled(trimmed.isEmpty || trimmed == path || problem != nil)
                }
            case .delete(let path):
                Label("Delete \((path as NSString).lastPathComponent)?", systemImage: "trash").font(.headline)
                Text("\(path) is removed from disk and the deletion is staged. Its current content, including uncommitted edits, is saved first: Undo in the notice brings it back, or discard the deletion in Changes.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack { Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Delete", role: .destructive) { model.deleteFile(path); dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20).frame(width: 460)
        .onAppear { text = target.path; focused = true }
    }

    func submit() {
        guard case .move(let path) = target, !trimmed.isEmpty, trimmed != path, problem == nil else { return }
        model.moveFile(path, to: trimmed); dismiss()
    }
}

/// Restore a file as it was in a commit: into its own path (local changes are snapshotted first) or as a new file.
struct RestoreFileSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let target: RestoreFileTarget
    enum Mode: String, CaseIterable, Identifiable { case inPlace = "Replace the file", asNew = "As a new file"; var id: String { rawValue } }
    @State private var mode: Mode = .inPlace
    @State private var newName = ""
    @State private var dirty: Bool?

    var suggestedName: String {
        let p = target.path as NSString, ext = p.pathExtension, base = (p.lastPathComponent as NSString).deletingPathExtension
        let file = "\(base) (\(target.commit.prefix(7)))" + (ext.isEmpty ? "" : ".\(ext)")
        return p.deletingLastPathComponent.isEmpty ? file : "\(p.deletingLastPathComponent)/\(file)"
    }
    var newProblem: String? {
        let t = newName.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return "Enter a path" }
        if t.hasPrefix("/") || t.split(separator: "/").contains("..") { return "Use a path inside the repository" }
        if let r = model.current, FileManager.default.fileExists(atPath: r.url.appendingPathComponent(t).path) { return "\(t) already exists" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Restore \((target.path as NSString).lastPathComponent)", systemImage: "clock.arrow.2.circlepath").font(.headline)
            Text("Put \(target.path) as it was in \(target.label) into the working copy. Nothing is committed or staged.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("", selection: $mode) { ForEach(Mode.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden()
            switch mode {
            case .inPlace:
                Group {
                    switch dirty {
                    case .some(true): Label("You have uncommitted changes to this file. They're saved in a snapshot first; Undo puts them back.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    case .some(false): Label("The file has no uncommitted changes. Undo returns it to the current version.", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    case .none: Label("Checking for local changes…", systemImage: "hourglass").foregroundStyle(.secondary)
                    }
                }.font(.caption)
            case .asNew:
                TextField("path/name.ext", text: $newName).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                if let p = newProblem { Text(p).font(.caption).foregroundStyle(.orange) }
                else { Text("The current file is left as it is.").font(.caption).foregroundStyle(.secondary) }
            }
            HStack { Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(mode == .inPlace ? "Restore" : "Save Copy") {
                    model.restoreFile(target, asNewFile: mode == .asNew ? newName.trimmingCharacters(in: .whitespaces) : nil); dismiss()
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                .disabled(mode == .asNew ? newProblem != nil : dirty == nil)
            }
        }
        .padding(20).frame(width: 480)
        .onAppear { newName = suggestedName }
        .task {
            guard let r = model.current else { return }
            let out = try? await Shell.check("git", ["--literal-pathspecs", "status", "--porcelain", "--", target.path], cwd: r.url)
            dirty = !(out ?? "").isEmpty
        }
    }
}
