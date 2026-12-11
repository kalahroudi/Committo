import Foundation

public struct ChangeNode: Identifiable, Hashable, Sendable {
    public var id: String { change?.id ?? "dir:" + path }
    public let name: String
    public let path: String
    public let change: FileChange?
    public let children: [ChangeNode]
    public let fileCount: Int
    public var isFolder: Bool { change == nil }
    public var filePaths: [String] { change.map { [$0.path] } ?? children.flatMap(\.filePaths) }
}

public struct ChangeRow: Identifiable, Hashable, Sendable {
    public var id: String { node.id }
    public let node: ChangeNode
    public let depth: Int
}

public enum ChangeTree {
    public static func build(_ changes: [FileChange]) -> [ChangeNode] {
        final class Dir { var dirs: [String: Dir] = [:]; var files: [FileChange] = [] }
        let root = Dir()
        for c in changes {
            var d = root
            let parts = c.path.split(separator: "/").map(String.init)
            for p in parts.dropLast() { if let n = d.dirs[p] { d = n } else { let n = Dir(); d.dirs[p] = n; d = n } }
            d.files.append(c)
        }
        func make(_ d: Dir, prefix: String) -> [ChangeNode] {
            let folders: [ChangeNode] = d.dirs.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { key in
                var name = key, node = d.dirs[key]!, path = prefix + key
                while node.files.isEmpty, node.dirs.count == 1, let (k, n) = node.dirs.first { name += "/" + k; path += "/" + k; node = n }
                let kids = make(node, prefix: path + "/")
                return ChangeNode(name: name, path: path, change: nil, children: kids, fileCount: kids.reduce(0) { $0 + $1.fileCount })
            }
            let files = d.files.sorted { ($0.path as NSString).lastPathComponent.localizedStandardCompare(($1.path as NSString).lastPathComponent) == .orderedAscending }
                .map { ChangeNode(name: ($0.path as NSString).lastPathComponent, path: $0.path, change: $0, children: [], fileCount: 1) }
            return folders + files
        }
        return make(root, prefix: "")
    }

    public static func flat(_ changes: [FileChange]) -> [ChangeRow] {
        changes.map { ChangeRow(node: ChangeNode(name: ($0.path as NSString).lastPathComponent, path: $0.path, change: $0, children: [], fileCount: 1), depth: 0) }
    }

    public static func rows(_ nodes: [ChangeNode], collapsed: Set<String>, depth: Int = 0) -> [ChangeRow] {
        nodes.flatMap { n -> [ChangeRow] in
            [ChangeRow(node: n, depth: depth)] + (n.isFolder && !collapsed.contains(n.id) ? rows(n.children, collapsed: collapsed, depth: depth + 1) : [])
        }
    }
}
