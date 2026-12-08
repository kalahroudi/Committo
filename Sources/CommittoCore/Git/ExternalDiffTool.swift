import Foundation

/// An external diff app, run as a shell template with `$LOCAL` (old side), `$REMOTE` (new side) and `$MERGED` (the
/// file's path in the repository). The values are passed as environment variables, so quoting them as `"$LOCAL"` is safe
/// for any file name.
public struct DiffTool: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var template: String
    /// The program the template runs, to check it is installed (nil: an app opened with `open -a`, checked by bundle).
    public var program: String?
    public var appBundle: String?

    public init(id: String, name: String, template: String, program: String? = nil, appBundle: String? = nil) {
        self.id = id; self.name = name; self.template = template; self.program = program; self.appBundle = appBundle
    }

    public static let presets: [DiffTool] = [
        DiffTool(id: "filemerge", name: "FileMerge", template: #"opendiff "$LOCAL" "$REMOTE""#, program: "opendiff"),
        DiffTool(id: "kaleidoscope", name: "Kaleidoscope", template: #"ksdiff --partial-changeset --relative-path "$MERGED" -- "$LOCAL" "$REMOTE""#, program: "ksdiff"),
        DiffTool(id: "beyondcompare", name: "Beyond Compare", template: #"bcomp "$LOCAL" "$REMOTE" -title1="$MERGED (old)" -title2="$MERGED (new)""#, program: "bcomp"),
        DiffTool(id: "vscode", name: "Visual Studio Code", template: #"code --diff "$LOCAL" "$REMOTE""#, program: "code"),
        DiffTool(id: "cursor", name: "Cursor", template: #"cursor --diff "$LOCAL" "$REMOTE""#, program: "cursor"),
        DiffTool(id: "zed", name: "Zed", template: #"zed --diff "$LOCAL" "$REMOTE""#, program: "zed"),
        DiffTool(id: "deltawalker", name: "DeltaWalker", template: #"open -a DeltaWalker --args "$LOCAL" "$REMOTE""#, appBundle: "DeltaWalker.app"),
    ]

    /// A template typed by the user.
    public static func custom(_ template: String) -> DiffTool { DiffTool(id: "custom", name: "Custom command", template: template) }

    /// Installed: its program is on PATH (or its app is in /Applications). Custom commands count as installed.
    public var isInstalled: Bool {
        if let program { return Shell.which(program) != nil }
        if let appBundle {
            return ["/Applications", NSHomeDirectory() + "/Applications"].contains { FileManager.default.fileExists(atPath: "\($0)/\(appBundle)") }
        }
        return !template.trimmingCharacters(in: .whitespaces).isEmpty
    }

    public static var installed: [DiffTool] { presets.filter(\.isInstalled) }

    /// Problems with a custom template; empty when usable.
    public var templateProblems: [String] {
        let t = template.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return ["Type a command."] }
        if !t.contains("$LOCAL") || !t.contains("$REMOTE") { return ["Use $LOCAL and $REMOTE for the two files, for example: mytool \"$LOCAL\" \"$REMOTE\""] }
        return []
    }

    /// Starts the tool and returns without waiting (many diff apps stay open until their window closes).
    @discardableResult
    public func launch(local: URL, remote: URL, merged: String, cwd: URL? = nil) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", template]
        var env = Shell.environment([:])
        env["LOCAL"] = local.path; env["REMOTE"] = remote.path; env["MERGED"] = merged
        p.environment = env
        if let cwd { p.currentDirectoryURL = cwd }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        return p
    }
}

extension GitRepository {
    /// Writes the two sides of `diff` at `place` to a fresh temporary folder, named after the file so tools show
    /// the right syntax: `old/<name>` and `new/<name>`. A side that doesn't exist is an empty file.
    public func diffToolFiles(_ diff: FileDiff, in place: ImageDiff.Place, root: URL = FileManager.default.temporaryDirectory) async throws -> (old: URL, new: URL) {
        let (oldSource, newSource) = ImageDiff.sources(for: diff, in: place)
        let dir = root.appendingPathComponent("committo-diff-\(UUID().uuidString.prefix(8))")
        let name = (diff.path as NSString).lastPathComponent
        let oldName = ((diff.oldPath ?? diff.path) as NSString).lastPathComponent
        let old = dir.appendingPathComponent("old").appendingPathComponent(oldName)
        let new = dir.appendingPathComponent("new").appendingPathComponent(name)
        for (url, source, path) in [(old, oldSource, diff.oldPath ?? diff.path), (new, newSource, diff.path)] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try await blob(path, at: source) ?? Data()
            try data.write(to: url)
            // The old side is history: make it read-only so edits don't go into a temporary copy by mistake.
            if url == old { try? FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path) }
        }
        return (old, new)
    }

    /// Opens `diff` in `tool`. For unstaged changes the new side is the real file, so edits in the tool land in the work tree.
    @discardableResult
    public func openInDiffTool(_ diff: FileDiff, in place: ImageDiff.Place, tool: DiffTool) async throws -> Process {
        var (old, new) = try await diffToolFiles(diff, in: place)
        if case .unstaged = place, !diff.isDeletedFile { new = url.appendingPathComponent(diff.path) }
        return try tool.launch(local: old, remote: new, merged: diff.path, cwd: url)
    }
}
