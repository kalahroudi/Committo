import SwiftUI
import CommittoCore

extension CommandPalette {
    /// ⌘K entries for branch and remote management: remote checkout, detached HEAD, upstream, remotes and tags.
    var branchAndRemoteActions: [PaletteAction] {
        var a: [PaletteAction] = []
        if let d = model.detached {
            a.append(.init(title: "Save detached HEAD to a branch…", symbol: "plus.square.on.square", key: "head-save") { $0.namingDetached = true })
            if let last = d.lastBranch {
                a.append(.init(title: "Go back to \(last)", symbol: "arrow.uturn.backward", key: AppModel.switchKey(.branch(last))) { $0.goBackFromDetached() })
            }
        }
        let locals = Set(model.branches.filter { !$0.isRemote }.map(\.name))
        a += model.branches.filter { $0.isRemote && !$0.name.hasSuffix("/HEAD") && !locals.contains(SwitchTarget.remoteBranch($0.name).localName) }.prefix(30).map { b in
            PaletteAction(title: "Check out \(b.name)", symbol: "cloud", key: AppModel.switchKey(.remoteBranch(b.name))) { $0.requestSwitch(.remoteBranch(b.name)) }
        }
        a += [
            .init(title: "New tag…", symbol: "tag", key: "tag") { $0.tagSheet = TagSheetRequest(mode: .create) },
            .init(title: "Add remote…", symbol: "server.rack", key: "remote-add") { $0.remoteSheet = RemoteSheetRequest(remote: nil) },
        ]
        if model.detached == nil, !model.status.branch.isEmpty {
            if model.status.upstream != nil {
                a.append(.init(title: "Stop tracking \(model.status.upstream ?? "")", symbol: "xmark.circle", key: "upstream") { $0.unsetUpstream() })
            }
            let current = model.status.upstream
            a += model.branches.filter { $0.isRemote && !$0.name.hasSuffix("/HEAD") && $0.name != current }.prefix(20).map { b in
                PaletteAction(title: "Set upstream to \(b.name)", symbol: "link", key: "upstream") { $0.setUpstream(b.name) }
            }
        }
        for r in model.remotes {
            a.append(.init(title: "Fetch \(r.name)", symbol: "arrow.triangle.2.circlepath", key: "remote-fetch:\(r.name)") { $0.fetchRemote(r) })
            a.append(.init(title: "Edit remote \(r.name)…", symbol: "server.rack") { $0.remoteSheet = RemoteSheetRequest(remote: r) })
        }
        for t in model.tags.prefix(10) {
            a.append(.init(title: "Move tag \(t.name)…", symbol: "arrow.right.to.line", key: "tag:\(t.name)") { $0.tagSheet = TagSheetRequest(mode: .move(t)) })
        }
        return a
    }
}
