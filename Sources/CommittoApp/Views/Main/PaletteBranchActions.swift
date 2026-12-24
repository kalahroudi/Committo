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
            .init(title: "Tags & releases…", symbol: "shippingbox") { $0.showReleases = true },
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

extension CommandPalette {
    /// ⌘K entries for submodules and Git LFS.
    var submoduleAndLFSActions: [PaletteAction] {
        var a: [PaletteAction] = [
            .init(title: "Add submodule…", symbol: "shippingbox", key: "submodule-add") { $0.repoTool = .addSubmodule },
            .init(title: "New branch with no history (orphan)…", symbol: "plus.square.dashed", key: "orphan") { $0.repoTool = .orphan },
            .init(title: "Repository maintenance (gc, repack, prune, fsck)…", symbol: "wrench.and.screwdriver") { $0.repoTool = .maintenance },
            .init(title: "Sparse checkout…", symbol: "line.3.horizontal.decrease.circle", key: "sparse") { $0.repoTool = .sparse },
            .init(title: "Partial clone (filter)…", symbol: "icloud.and.arrow.down", key: "partial-clone") { $0.repoTool = .partialClone },
            .init(title: "Mailmap and attributes…", symbol: "doc.badge.gearshape") { $0.repoTool = .repoFiles },
            .init(title: "Export ZIP of the current commit…", symbol: "doc.zipper", key: "export") { $0.exportZip("HEAD", label: "head") },
            .init(title: "Save a bundle of every branch and tag…", symbol: "shippingbox.and.arrow.backward", key: "export") { $0.exportBundle() },
            .init(title: "Fetch git notes", symbol: "note.text", key: "notes-sync") { $0.syncNotes(push: false) },
            .init(title: "Push git notes", symbol: "note.text.badge.plus", key: "notes-sync") { $0.syncNotes(push: true) },
        ]
        if !model.submodules.isEmpty {
            for s in model.submodules.prefix(20) { a.append(.init(title: "Remove submodule \(s.path)…", symbol: "trash") { $0.repoTool = .removeSubmodule(s) }) }
            a.append(.init(title: "Update all submodules", symbol: "arrow.down.circle", key: AppModel.submoduleKey(nil)) { $0.updateSubmodules() })
            a.append(.init(title: "Sync submodule URLs", symbol: "link", key: "submodule-sync") { $0.syncSubmodules() })
            for s in model.submodules.prefix(20) where s.initialised {
                a.append(.init(title: "Open submodule \(s.path)", symbol: "arrow.up.forward.app") { $0.openSubmodule(s) })
            }
        }
        guard let lfs = model.lfs else { return a }
        if lfs.installed {
            a.append(.init(title: "Track files with Git LFS…", symbol: "plus", key: "lfs-track") { $0.lfsTrackRequest = LFSTrackRequest() })
            a.append(.init(title: "Clean up old LFS files…", symbol: "trash.slash", key: "lfs-prune") { $0.repoTool = .lfsPrune })
            if !lfs.missing.isEmpty {
                a.append(.init(title: "Download \(lfs.missing.count) missing LFS files", symbol: "icloud.and.arrow.down", key: "lfs-pull") { $0.lfsDownloadMissing() })
            }
            if !lfs.patterns.isEmpty {
                a.append(.init(title: "Lock a file (Git LFS)…", symbol: "lock") { $0.pickFileToLock() })
                a.append(.init(title: "Show LFS locks", symbol: "lock.rectangle.stack", key: "lfs-locks") { $0.pane = .branches; $0.loadLFSLocks() })
            }
        } else if !lfs.patterns.isEmpty {
            a.append(.init(title: "Install git-lfs", symbol: "arrow.down.app", key: "lfs-install") { $0.installGitLFS() })
        }
        return a
    }
}
